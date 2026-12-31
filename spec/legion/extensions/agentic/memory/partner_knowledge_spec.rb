# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge'

RSpec.describe Legion::Extensions::Agentic::Memory::PartnerKnowledge do
  let(:scope) { token('first agent, human, project') }
  let(:conversation) { token('first conversation') }
  let(:other) { token('other conversation') }
  let(:claim) do
    { kind: 'preference', action: 'assert', scope: 'project', topic: 'Gestión de pruebas',
      value: 'Comparaciones visuales', cues: %w[gráficos 比較], source: 'explicit', confidence: 0.91 }
  end
  let(:state) { observe(nil, claim) }
  let(:fact) { review(state)[:facts].first }

  def token(text)
    Digest::SHA256.hexdigest(text.to_s)
  end

  def observe(prior, *concepts, event: 1, chat: conversation, **turn)
    described_class.observe(state: prior, scope: scope, evidence_id: token(event), conversation: chat, turn: turn.merge(concepts: concepts))
  end

  def review(prior)
    described_class.review(state: prior, scope: scope)
  end

  def recall(prior, chat: conversation, **turn)
    described_class.recall(state: prior, scope: scope, conversation: chat, turn: turn)
  end

  def round_trip(prior)
    Legion::JSON.load(Legion::JSON.dump(prior))
  end

  private :token, :observe, :review, :recall, :round_trip

  describe 'source-preserving schema 2' do
    let(:inference) { claim.merge(source: 'inferred', confidence: 0.8) }
    let(:basis) { [%w[accepted_turn event-1 revision-1]] }

    def sourced(prior, event:, roots:, chat: token("chat #{event}"), **metadata)
      described_class.observe(state: prior, scope: scope, turn: { concepts: [inference] }, schema: 2,
                              evidence_id: token(event), conversation: chat, basis: roots,
                              occurred_at: '2026-12-01T10:00:00Z', speaker: 'speaker-1', **metadata)
    end

    it 'retains the original occurrence through relays, cold reads and changed recall' do
      original = sourced(nil, event: 1, roots: basis)
      relayed = sourced(round_trip(original), event: 2, roots: [%w[accepted_turn event-1 revision-2]],
                        occurred_at: '2026-12-02T10:00:00Z', speaker: 'relay')
      expect(relayed[:entries].first[:evidence]).to eq(original[:entries].first[:evidence])
      view = review(round_trip(relayed))
      expect(view[:facts]).to be_empty
      expect(view[:hypotheses].first).to include(evidence_ids: [token(1)], evidence: original[:entries].first[:evidence])
      expect(described_class.hypotheses(state: relayed, scope: scope, conversation: token('chat 2'),
                                        turn: { input_id: token(2), relevant_ids: [] })).to eq([])
      third = sourced(relayed, event: 3, roots: [%w[accepted_turn event-3 revision-1]])
      stored = round_trip(third)
      id = stored[:entries].first[:id]
      expect(review(stored)[:facts].first[:evidence_ids]).to eq([token(1), token(3)])
      expect(recall(stored, relevant_ids: [id]).first[:evidence].first[:basis]).to eq(basis)
      expect(recall(stored, relevant_ids: [])).to eq([])
      expect(round_trip(third)).to eq(stored)
      %w[assistant tool dream].each do |role|
        rejected = sourced(stored, event: 4, roots: basis, turn: { role: role, concepts: [inference] })
        expect(rejected).to eq(stored)
      end
    end

    it 'collapses transitive root overlaps and never corroborates unknown ancestry' do
      first = sourced(nil, event: 1, roots: basis)
      second_basis = [%w[accepted_turn event-2 revision-1]]
      second = sourced(first, event: 2, roots: second_basis)
      joined = sourced(second, event: 3, roots: basis + second_basis)
      expect(review(round_trip(joined))[:facts]).to be_empty
      expect(review(joined)[:hypotheses].first[:evidence_ids]).to eq([token(1)])
      unknown = sourced(nil, event: 1, roots: [])
      unknown = sourced(unknown, event: 2, roots: [])
      expect(review(unknown)[:hypotheses].first[:evidence_ids]).to eq([])
      expect(review(unknown)[:facts]).to be_empty
    end

    it 'retains the earlier roots when a conversation supplies another occurrence' do
      first = sourced(nil, event: 1, roots: basis)
      second = sourced(first, event: 2, chat: token('chat 1'), roots: [%w[chat event-2 revision-1]])
      repeated = sourced(round_trip(second), event: 3, roots: basis)
      expect(review(repeated)[:facts]).to be_empty
      expect(review(repeated)[:hypotheses].first[:evidence_ids]).to eq([token(1)])
      expect(second[:entries].first[:evidence].first[:basis]).to include(*basis)
    end

    it 'keeps default v1 bytes, preserves IDs on conversion and refuses malformed or downgraded state' do
      old = round_trip(state)
      expect(old[:schema]).to eq(1)
      converted = described_class.observe(state: old, scope: scope, turn: {}, evidence_id: token(2), conversation: other, schema: 2)
      expect(converted.except(:schema, :entries)).to eq(old.except(:schema, :entries))
      expect(converted[:entries].first.except(:evidence)).to eq(old[:entries].first.except(:evidence))
      expect(converted[:entries].first[:evidence]).to eq(old[:entries].first[:evidence].map { |item| item.merge(basis: [], occurred_at: nil, speaker: nil) })
      expect(described_class.valid?(state: round_trip(converted), scope: scope)).to be true
      expect(described_class.valid?(state: converted.merge(schema: 1), scope: scope)).to be false
      [false, basis + basis, [%w[kind incomplete]], [%W[bad\nkind ref rev]], [['kind', 'x' * 321, 'rev']]].each do |roots|
        expect { sourced(converted, event: 3, roots: roots) }.to raise_error(described_class::InvalidState)
      end
      expect do
        described_class.observe(state: converted, scope: scope, turn: {}, evidence_id: token(3), conversation: other, schema: 1)
      end.to raise_error(described_class::InvalidState)
      expect(round_trip(state)).to eq(old)
    end
  end

  describe 'source-bound work' do
    let(:work) { claim.merge(kind: 'need', topic: 'Rehearsal', value: 'Checklist for each rehearsal') }
    let(:requirement) { { source: 'venue and safety manuals', scope: 'item', references: %w[venue.md safety.md] } }
    let(:qualified) { work.merge(evidence_requirement: requirement) }

    context 'when a person specifies the deliverable for one need' do
      let(:product) { { format: 'checklist', criteria: ['Verify the execution count', 'Check recovery separately'] } }
      let(:challenge) { { kind: 'independent_challenge', claim: 'A restart guarantees one child' } }
      let(:original) { qualified.merge(review_requirement: challenge) }
      let(:request) { original.merge(deliverable_requirement: product) }
      let(:snapshot) { round_trip(observe(nil, request)) }
      let(:id) { snapshot[:entries].first[:id] }

      it 'leaves an identical replacement untouched without consuming the evidence ID' do
        [work, qualified.merge(kind: 'opportunity'), original, request].each do |item|
          initial = round_trip(observe(nil, item))
          target = initial[:entries].first.fetch(:id)
          options = { scope: scope, id: target, outcome: 'corrected', evidence_id: token(2) }
          unchanged = described_class.feedback(state: initial, replacement: item[:value].dup, **options)
          expect(round_trip(unchanged)).to eq(initial)
          expect(unchanged[:entries].first).not_to equal(initial[:entries].first)
          expect(described_class.feedback(state: unchanged, replacement: item[:value], **options)).to eq(initial)

          changed = described_class.feedback(state: unchanged, replacement: 'New work for another venue', **options)
          replacement = review(round_trip(changed))[:facts].fetch(0)
          expect(replacement).to include(value: 'New work for another venue', evidence_ids: [token(2)])
          expect(replacement[:id]).not_to eq(target)
          expect(replacement.keys & %i[evidence_requirement review_requirement deliverable_requirement]).to be_empty
          expect(described_class.feedback(state: changed, replacement: item[:value], **options)).to eq(changed)
        end
      end

      it 'distinguishes a reviewed amendment from an unchanged correction of the same work' do
        same = described_class.feedback(state: snapshot, scope: scope, id: id, outcome: 'corrected',
                                        replacement: work[:value], evidence_id: token(2))
        expect(same).to eq(snapshot)
        amended = work.merge(action: 'correct', ref: id, deliverable_requirement: product.merge(criteria: ['Check the count twice']))
        revised = observe(same, amended, event: 2, chat: other)
        row = review(round_trip(revised))[:facts].first
        expect(row).to include(evidence_requirement: requirement, review_requirement: challenge,
                               deliverable_requirement: amended[:deliverable_requirement])
        expect(row[:id]).not_to eq(id)
        expect(observe(revised, amended, event: 3, chat: other)).to eq(revised)
      end

      it 'keeps corrections to case-sensitive units distinct' do
        initial = observe(nil, request.merge(value: 'Compare the total in MB'))
        replacement = described_class.feedback(state: initial, scope: scope, id: initial[:entries].first[:id],
                                               outcome: 'corrected', replacement: 'Compare the total in Mb', evidence_id: token(2))
        expect(review(replacement)[:facts].first).to include(value: 'Compare the total in Mb')
      end

      it 'preserves a restored need when a fresh amendment repeats any set of its existing requirements' do
        conditions = request.slice(:evidence_requirement, :review_requirement, :deliverable_requirement)
        (1..conditions.size).each do |size|
          conditions.keys.combination(size) do |keys|
            repeat = work.merge(action: 'correct', ref: id, **conditions.slice(*keys))
            result = observe(round_trip(snapshot), repeat, event: 2, chat: other)
            expect(result).to eq(snapshot)
            expect(review(result)[:facts].first).to include(id: id, evidence_ids: [token(1)])
          end
        end
      end

      context 'when a caller checks for an unchanged work requirement' do
        let(:repeat) { work.merge(action: 'correct', ref: id, deliverable_requirement: product) }

        def observe_amendment(*edits, prior: snapshot, held: [], event: 2, **metadata)
          notices = []
          after = described_class.observe(state: prior, scope: scope, conversation: other, evidence_id: token(event),
                                          held_ids: held, turn: metadata.merge(concepts: edits)) do |**outcome|
            notices << outcome
          end
          [after, notices]
        end

        it 'reports only the immutable current identity for each exact amendment' do
          keys = %i[evidence_requirement review_requirement deliverable_requirement]
          (1..keys.length).each do |count|
            keys.combination(count) do |fields|
              item = work.merge(action: 'correct', ref: id, **request.slice(*fields))
              after, notices = observe_amendment(item)
              expect(after).to eq(snapshot)
              expect(notices).to eq([{ unchanged_work_id: id }])
              expect(notices.first[:unchanged_work_id]).to be_frozen
              expect(notices.first[:unchanged_work_id]).not_to equal(id)
            end
          end
        end

        it 'allows a mention to update its conversation without giving the work a new vote' do
          after, notices = observe_amendment(repeat, relevant_ids: [id])
          expect(after[:entries]).to eq(snapshot[:entries])
          expect(after[:episodes].last).to include(id: token(2), conversation: other, fact_ids: [id])
          expect(notices).to eq([{ unchanged_work_id: id }])
          expect(observe_amendment(repeat, prior: after).last).to be_empty
        end

        it 'does not report rejected, held, missing, unbound or repeated inputs as confirmed matches' do
          [repeat.merge(ref: token('other fact')), repeat.merge(ref: nil), repeat.merge(scope: 'standing'),
           repeat.merge(confidence: 0.79), repeat.merge(source: 'inferred'),
           repeat.merge(deliverable_requirement: product.merge(format: 'unknown')),
           original.merge(action: 'correct', ref: nil)].each do |edit|
            expect(observe_amendment(edit).last).to be_empty
          end
          expect(observe_amendment(repeat, event: 1).last).to be_empty
          expect(observe_amendment(repeat, held: [id]).last).to be_empty
          expect(observe_amendment(repeat, role: 'assistant').last).to be_empty
          expect(observe_amendment(repeat, quoted: true).last).to be_empty
          expect(observe_amendment(repeat, replayed: true).last).to be_empty
          withdrawn = described_class.forget(state: snapshot, scope: scope, id: id)
          expect(observe_amendment(repeat, prior: withdrawn)).to eq([withdrawn, []])
        end

        it 'requires an established fact even when an amendment has higher confidence' do
          before = snapshot
          policy = { direct_threshold: 0.95 }
          Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: policy } } }) do
            expect(review(before)[:facts]).to be_empty
            expect(observe_amendment(repeat.merge(confidence: 0.99), prior: before).last).to be_empty
          end
          disputed = observe(before, work.merge(value: 'A different plan for the same rehearsal'), event: 3, chat: other)
          expect(review(disputed)[:facts]).to be_empty
          expect(observe_amendment(repeat, prior: disputed).last).to be_empty
        end

        it 'requires enough confidence to confirm a repeated source or accept a different one' do
          initial = round_trip(observe(nil, request.merge(confidence: 0.98)))
          target = initial[:entries].first.fetch(:id)
          edit = qualified.merge(action: 'correct', ref: target, confidence: 0.90)
          change = edit.merge(evidence_requirement: requirement.merge(source: 'stage manual', references: ['stage.md']))
          policy = { direct_threshold: 0.95 }
          Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: policy } } }) do
            expect(observe_amendment(edit, prior: initial)).to eq([initial, []])
            expect(observe_amendment(change, prior: initial)).to eq([initial, []])
            expect(observe_amendment(edit.merge(confidence: 0.95), prior: initial))
              .to eq([initial, [{ unchanged_work_id: target }]])
            revised, notices = observe_amendment(change.merge(confidence: 0.95), prior: initial)
            expect(notices).to be_empty
            updated = review(round_trip(revised))[:facts].fetch(0)
            expect(updated).to include(evidence_requirement: change[:evidence_requirement], review_requirement: challenge,
                                       deliverable_requirement: product)
            expect(updated[:id]).not_to eq(target)
          end
        end

        it 'confirms only a complete unchanged passage request and withholds stale or malformed amendments' do
          quoted = request.merge(evidence_requirement: requirement.merge(display: 'verbatim'))
          initial = round_trip(observe(nil, quoted))
          target = initial[:entries].first.fetch(:id)
          edit = quoted.merge(action: 'correct', ref: target)
          expect(observe_amendment(edit, prior: initial)).to eq([initial, [{ unchanged_work_id: target }]])
          expect(observe_amendment(edit, prior: initial, held: [target])).to eq([initial, []])
          expect(observe_amendment(edit.merge(ref: id), prior: initial)).to eq([initial, []])
          malformed = edit.merge(evidence_requirement: requirement.merge(display: nil))
          expect(observe_amendment(malformed, prior: initial)).to eq([initial, []])
          expect(observe_amendment(edit.merge(evidence_requirement: requirement), prior: initial).last).to be_empty
        end

        it 'never certifies a mixed turn or a changed or untyped replacement' do
          amended = repeat.merge(deliverable_requirement: product.merge(criteria: product[:criteria].reverse))
          [nil, false, repeat, amended, work.merge(action: 'forget', ref: id), repeat.merge(ref: token('stale'))].each do |other_edit|
            expect(observe_amendment(repeat, other_edit).last).to be_empty
            expect(observe_amendment(other_edit, repeat).last).to be_empty
          end
          [amended, repeat.merge(value: work[:value].upcase), work.merge(action: 'correct', ref: id)].each do |change|
            after, notices = observe_amendment(change)
            expect(notices).to be_empty
            expect(after[:entries].first[:id]).not_to eq(id)
          end
        end

        it 'does not certify an unchanged target if retention evicted another fact' do
          before = observe(nil, claim, request)
          policy = { max_entries: 1 }
          Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: policy } } }) do
            result, notices = observe_amendment(repeat, prior: before, relevant_ids: [id])
            expect(result[:entries].map { |entry| entry[:id] }).to eq([id])
            expect(notices).to be_empty
          end
        end
      end

      it 'applies a changed condition once and never restores a withdrawn target from a stale amendment' do
        addition = product.merge(criteria: product[:criteria].reverse)
        amendment = work.merge(action: 'correct', ref: id, deliverable_requirement: addition)
        changed = round_trip(observe(snapshot, amendment, event: 2))
        current = review(changed)[:facts].first
        expect(current).to include(deliverable_requirement: addition, review_requirement: challenge, evidence_requirement: requirement)
        expect(current[:id]).not_to eq(id)
        repeat = amendment.merge(ref: current[:id])
        expect(observe(changed, repeat, event: 3, chat: other)).to eq(changed)
        withdrawn = described_class.feedback(state: changed, scope: scope, id: current[:id], outcome: 'forgotten', evidence_id: token(3))
        expect(review(withdrawn)[:facts]).to be_empty
        expect(observe(withdrawn, repeat, event: 4)).to eq(withdrawn)
      end

      it 'requires exact text even when the work has the same conditions and a case-folded match' do
        first = observe(nil, request.merge(value: 'Compare the total in MB'))
        target = first[:entries].first.fetch(:id)
        corrected = request.merge(action: 'correct', ref: target, value: 'Compare the total in Mb')
        row = review(observe(first, corrected, event: 2))[:facts].first
        expect(row).to include(value: corrected[:value], deliverable_requirement: product)
        expect(row[:id]).not_to eq(target)
      end

      it 'preserves legacy IDs and returns all three requirements on the same established fact' do
        legacy = [scope, 'need', 'project', 'rehearsal', 'checklist for each rehearsal', token(1),
                  requirement.values_at(:source, :references, :scope), challenge.values_at(:kind, :claim)]
        earlier = review(observe(nil, original))[:facts].first
        expect(earlier[:id]).to eq(token(Legion::JSON.dump(legacy)))
        expect(earlier).not_to have_key(:deliverable_requirement)
        expect(id).not_to eq(earlier[:id])
        item = review(snapshot)[:facts].fetch(0)
        expect(item).to include(deliverable_requirement: product, review_requirement: challenge, evidence_requirement: requirement)
        expect(item).not_to have_key(:approach)
        expect(recall(snapshot, relevant_ids: [id])).to eq([item])
        expect(described_class.recent(state: snapshot, scope: scope, conversation: conversation).first).not_to have_key(:deliverable_requirement)
        item[:deliverable_requirement][:criteria].clear
        expect(review(snapshot)[:facts].first[:deliverable_requirement]).to eq(product)
        expect(described_class.valid?(state: snapshot, scope: token('other project'))).to be(false)
      end

      it 'supports a format alone and the full UTF-8 snapshot size on an explicit standing need' do
        %w[checklist comparison draft diagnostic_questions].each do |format|
          [[], Array.new(4) { |index| "#{'é' * 159}-#{index}" }].each do |criteria|
            condition = { format: format, criteria: criteria }
            result = round_trip(observe(nil, work.merge(scope: 'standing', deliverable_requirement: condition)))
            expect(review(result)[:facts]).to contain_exactly(include(scope: 'standing', deliverable_requirement: condition))
          end
        end
      end

      context 'when a reviewed item checklist requests exact passages' do
        let(:passages) { requirement.merge(display: 'verbatim') }
        let(:quoted_request) { request.merge(evidence_requirement: passages) }
        let(:quoted) { round_trip(observe(nil, quoted_request)) }
        let(:quoted_id) { quoted[:entries].first.fetch(:id) }

        it 'keeps the original identity without display and binds the choice to this checklist on restore' do
          # This three-requirement fixture was recorded with Memory 0.2.17.
          expect(id).to eq('a6d8af887d2f9ed69d75f35eb43d4f3855f91ec316bb1125fade6f832acb1e14')
          # The same fixture with display was recorded with Memory 0.2.18.
          expect(quoted_id).to eq('7fba05bf691e19e8e4f1b9601a240b676092e4d2de88fa858eaef2a043d4478c')
          expect(described_class.valid?(state: quoted, scope: scope)).to be(true)
          expect(review(quoted)[:facts]).to contain_exactly(include(id: quoted_id, evidence_requirement: passages,
                                                                    review_requirement: challenge, deliverable_requirement: product))
          expect(recall(quoted, relevant_ids: [id])).to be_empty
          expect(recall(quoted, relevant_ids: [quoted_id]).first[:evidence_requirement]).to eq(passages)
          recent = described_class.recent(state: quoted, scope: scope, conversation: conversation)
          expect(recent.first).not_to have_key(:evidence_requirement)

          [snapshot, quoted].each do |prior|
            altered = round_trip(prior)
            altered[:entries].first[:evidence_requirement] = prior == quoted ? requirement : passages
            expect(described_class.valid?(state: altered, scope: scope)).to be(false)
            expect { observe(altered, work, event: 2) }.to raise_error(Legion::Extensions::Agentic::Memory::PartnerKnowledge::InvalidState)
          end
        end

        it 'requires the reviewed checklist and the existing confidence and ownership checks' do
          [quoted_request.except(:deliverable_requirement), quoted_request.merge(kind: 'opportunity'),
           quoted_request.merge(scope: 'turn'), quoted_request.merge(source: 'inferred'), quoted_request.merge(confidence: 0.79),
           quoted_request.merge(deliverable_requirement: product.merge(format: 'draft')),
           quoted_request.merge(evidence_requirement: passages.merge(scope: 'work'))].each do |input|
            expect(observe(nil, input)[:entries]).to be_empty
          end
          expect(observe(nil, quoted_request, role: 'assistant')[:entries]).to be_empty
          expect(observe(nil, quoted_request, quoted: true)[:entries]).to be_empty
          expect(observe(nil, quoted_request.merge(scope: 'standing'))[:entries].size).to eq(1)
          original_state = snapshot
          Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: { direct_threshold: 0.95 } } } }) do
            expect(observe(original_state, quoted_request, event: 2, chat: other)).to eq(original_state)
          end
        end

        it 'rejects malformed or extra evidence fields without changing or crediting existing work' do
          invalid = [nil, 'verbatim', passages.except(:references), passages.merge(quote: 'An excerpt'), passages.merge(grant: true),
                     passages.merge(references: %w[venue.md VENUE.md]), passages.merge('display' => 'verbatim')]
          invalid.concat([nil, true, false, :verbatim, 'yes', 'verbatim ', ['verbatim']].map { |choice| passages.merge(display: choice) })
          invalid.each do |item|
            input = request.merge(evidence_requirement: item)
            expect(observe(snapshot, input, event: 2, chat: other)).to eq(snapshot)
            expect(observe(quoted, input.merge(action: 'correct', ref: quoted_id), event: 2)).to eq(quoted)
          end
        end

        it 'adds display only for the full source set and preserves the original reference order' do
          [[], ['venue.md'], ['VENUE.md'], ['ｓａｆｅｔｙ.md']].each do |labels|
            incomplete = request.merge(evidence_requirement: passages.merge(references: labels))
            expect(observe(snapshot, incomplete, event: 2, chat: other)).to eq(snapshot)
          end
          full = quoted_request.merge(evidence_requirement: passages.merge(references: %w[SAFETY.md venue.md]))
          upgraded = round_trip(observe(snapshot, full, event: 2, chat: other))
          item = review(upgraded)[:facts].first
          expect(item).to include(evidence_requirement: passages, review_requirement: challenge, deliverable_requirement: product, evidence_ids: [token(2)])
          expect(item[:id]).not_to eq(id)
          expect(observe(upgraded, full, event: 2, chat: other)).to eq(upgraded)
        end

        it 'keeps all required labels when Language rebuilds the source phrase from a shorter list' do
          documents = requirement.merge(source: 'venue.md or safety.md')
          initial = round_trip(observe(nil, request.merge(evidence_requirement: documents)))
          target = initial[:entries].first.fetch(:id)
          %w[venue.md VENUE.md safety.md].each do |name|
            subset = documents.merge(source: name, references: [name])
            partial = request.merge(evidence_requirement: subset.merge(display: 'verbatim'))
            expect(observe(initial, partial, event: 2, chat: other)).to eq(initial)

            repeated = observe(initial, request.merge(evidence_requirement: subset), event: 2, chat: other)
            expect(review(round_trip(repeated))[:facts]).to contain_exactly(
              include(id: target, evidence_requirement: documents, evidence_ids: [token(1), token(2)])
            )
          end
        end

        it 'recognizes a reordered list in the source phrase without discarding a changed qualifier' do
          documents = requirement.merge(source: 'venue.md or safety.md')
          initial = round_trip(observe(nil, request.merge(evidence_requirement: documents)))
          reversed = documents.merge(source: 'SAFETY.md or venue.md', references: %w[SAFETY.md venue.md])
          repeated = observe(initial, request.merge(evidence_requirement: reversed), event: 2, chat: other)
          expect(review(repeated)[:facts]).to contain_exactly(include(id: initial[:entries].first[:id], evidence_requirement: documents))

          upgrade = request.merge(evidence_requirement: reversed.merge(display: 'verbatim'))
          changed = observe(initial, upgrade, event: 2, chat: other)
          expect(review(changed)[:facts].first[:evidence_requirement]).to eq(documents.merge(display: 'verbatim'))
          revised = reversed.merge(source: 'SAFETY.md and venue.md')
          replacement = observe(initial, request.merge(evidence_requirement: revised), event: 2, chat: other)
          expect(review(replacement)[:facts].first[:evidence_requirement]).to eq(revised)
        end

        it 'requires a correction when a new label replaces only part of the list' do
          mixed = passages.merge(source: 'venue.md or lighting.md', references: %w[venue.md lighting.md])
          change = request.merge(evidence_requirement: mixed)
          expect(observe(snapshot, change, event: 2, chat: other)).to eq(snapshot)
          revised = observe(snapshot, change.merge(action: 'correct', ref: id), event: 2)
          expect(review(revised)[:facts]).to contain_exactly(include(evidence_requirement: mixed, evidence_ids: [token(2)]))
        end

        it 'accepts a narrower passage request only on a correction to the current fact' do
          single = passages.merge(source: 'venue.md', references: ['venue.md'])
          change = request.merge(evidence_requirement: single)
          unchanged = observe(snapshot, change, event: 2, chat: other)
          expect(unchanged).to eq(snapshot)
          expect(observe(unchanged, change.merge(action: 'correct', ref: quoted_id), event: 2)).to eq(snapshot)
          revised = round_trip(observe(unchanged, change.merge(action: 'correct', ref: id), event: 2))
          expect(review(revised)[:facts]).to contain_exactly(include(evidence_requirement: single, evidence_ids: [token(2)]))
          expect(recall(revised, relevant_ids: [id])).to be_empty
        end

        it 'uses a newly named document with its own display choice and retires the old ID' do
          replacement = passages.merge(source: 'lighting.md', references: ['lighting.md'])
          changed = observe(snapshot, request.merge(evidence_requirement: replacement), event: 2, chat: other)
          expect(review(round_trip(changed))[:facts]).to contain_exactly(
            include(evidence_requirement: replacement, evidence_ids: [token(2)], deliverable_requirement: product, review_requirement: challenge)
          )
          expect(recall(changed, relevant_ids: [id])).to be_empty
        end

        it 'preserves display on ordinary corroboration and returns to references alone on a bound correction' do
          [work, request, request.merge(evidence_requirement: requirement.merge(references: ['venue.md']))].each do |input|
            result = round_trip(observe(quoted, input, event: 2, chat: other))
            expect(review(result)[:facts]).to contain_exactly(include(id: quoted_id, evidence_requirement: passages))
          end
          edit = qualified.merge(action: 'correct', ref: quoted_id)
          expect(observe(quoted, edit.except(:ref), event: 2)).to eq(quoted)
          expect(observe(quoted, edit.merge(ref: id), event: 2)).to eq(quoted)
          amended = round_trip(observe(quoted, edit, event: 2))
          current = review(amended)[:facts].first
          expect(current).to include(evidence_requirement: requirement, review_requirement: challenge, deliverable_requirement: product)
          expect(current[:id]).not_to eq(quoted_id)
          expect(observe(amended, edit, event: 3)).to eq(amended)
        end

        it 'withholds incompatible product changes and never transfers display to replacement sources' do
          draft = work.merge(deliverable_requirement: product.merge(format: 'draft'))
          expect(observe(quoted, draft, event: 2, chat: other)).to eq(quoted)
          amendment = draft.merge(action: 'correct', ref: quoted_id)
          expect(observe(quoted, amendment, event: 2)).to eq(quoted)
          changed = observe(quoted, amendment.merge(evidence_requirement: requirement), event: 2)
          expect(review(round_trip(changed))[:facts].first).to include(deliverable_requirement: draft[:deliverable_requirement],
                                                                       evidence_requirement: requirement, review_requirement: challenge)

          [requirement.merge(source: 'other venue'), requirement.merge(references: ['other.md']), requirement.merge(scope: 'work')].each do |source|
            replacement = observe(quoted, work.merge(evidence_requirement: source), event: 2)
            expect(review(round_trip(replacement))[:facts].first[:evidence_requirement]).to eq(source)
          end
        end
      end

      it 'rejects malformed products and extra authority without downgrading the need' do
        invalid = [nil, {}, product.except(:criteria), product.merge(format: 'publish'), product.merge(tool: 'send'),
                   product.merge(evidence: 'raw input'), product.merge(grant: true), product.merge('format' => 'draft')]
        criteria = [nil, 'text', [false], [''], [' trailing '], ["two\nlines"], ['é' * 161], ["\xff".b], %w[one ONE],
                    %w[one two three four five], ['https://example.org']]
        invalid.concat(criteria.map { |list| product.merge(criteria: list) })
        invalid.each do |entry|
          expect(observe(nil, original.merge(deliverable_requirement: entry))[:entries]).to be_empty
        end
      end

      it 'admits only explicit durable needs and never infers a format from a cue, preference or copied text' do
        [{ kind: 'preference' }, { kind: 'opportunity' }, { kind: 'interest' }, { scope: 'turn' }, { source: 'inferred' },
         { confidence: 0.79 }, { action: 'correct' }, { action: 'confirm' }].each do |change|
          expect(observe(nil, request.merge(change))[:entries]).to be_empty
        end
        [{ generated: true }, { role: 'assistant' }, { source_type: 'tool' }, { document: true }, { replay: true },
         { content: product[:criteria].first }].each do |metadata|
          expect(observe(nil, request, **metadata)[:entries]).to be_empty
        end
        plain = observe(nil, work.merge(approach: 'checklist', cues: ['checklist']))
        expect(review(plain)[:facts].first.keys & %i[approach deliverable_requirement]).to be_empty
      end

      it 'preserves criteria on an abbreviated assertion and treats an exact retry as one event' do
        [work, original, request, request.merge(deliverable_requirement: product.merge(criteria: product[:criteria].reverse)),
         request.merge(deliverable_requirement: product.merge(criteria: []))].each do |repeat|
          repeated = round_trip(observe(snapshot, repeat, event: 2, chat: other))
          expect(review(repeated)[:facts]).to contain_exactly(include(id: id, deliverable_requirement: product, evidence_ids: [token(1), token(2)]))
          expect(observe(repeated, repeat, event: 2, chat: other)).to eq(repeated)
        end
      end

      it 'preserves the other conditions on a scoped correction and retires obsolete IDs' do
        conditions = request.slice(:deliverable_requirement, :evidence_requirement, :review_requirement)
        changes = [{ deliverable_requirement: product.merge(format: 'draft') }, { deliverable_requirement: product.merge(criteria: []) },
                   { review_requirement: challenge.merge(claim: 'The next run recovers every event') },
                   { evidence_requirement: requirement.merge(references: ['venue.md']) }]
        changes.each do |change|
          update = work.merge(change, action: 'correct', ref: id)
          result = round_trip(observe(snapshot, update, event: 2))
          revised = review(result)[:facts].fetch(0)
          expect(revised).to include(conditions.merge(change))
          expect(revised[:id]).not_to eq(id)
          expect(recall(result, relevant_ids: [id])).to be_empty
          expect(observe(result, update, event: 3)).to eq(result)
        end
      end

      it 'keeps citations and challenges separate when the caller corrected two different needs' do
        second = work.merge(topic: 'Lighting', value: 'Check the lighting panel')
        initial = observe(nil, qualified, second.merge(review_requirement: challenge))
        first_id, second_id = initial[:entries].map { |row| row[:id] }
        update = work.merge(action: 'correct', ref: first_id, deliverable_requirement: product)
        expect(observe(initial, update.except(:ref), event: 2)).to eq(initial)
        expect(observe(initial, update.merge(scope: 'standing'), event: 2)).to eq(initial)

        result = round_trip(observe(initial, update, event: 2))
        facts = review(result)[:facts].to_h { |row| [row[:topic], row] }
        expect(facts.fetch('Rehearsal')).to include(evidence_requirement: requirement, deliverable_requirement: product)
        expect(facts.fetch('Rehearsal')).not_to have_key(:review_requirement)
        expect(facts.fetch('Lighting')).to include(id: second_id, review_requirement: challenge)
        expect(facts.fetch('Lighting').keys & %i[evidence_requirement deliverable_requirement]).to be_empty

        revised = work.merge(deliverable_requirement: product.merge(criteria: ['Check the panel before rehearsal']))
        replacement = review(observe(result, revised, event: 3))[:facts].find { |row| row[:topic] == 'Rehearsal' }
        expect(replacement[:id]).not_to eq(facts.fetch('Rehearsal')[:id])
        expect(replacement).to include(evidence_requirement: requirement, deliverable_requirement: revised[:deliverable_requirement])
      end

      context 'when different products use the same topic' do
        let(:other_source) { requirement.merge(source: 'lighting.md and sound.md', references: %w[lighting.md sound.md]) }
        let(:other_product) { product.merge(criteria: ['Check the bulbs', 'Test the speakers']) }
        let(:other_request) { work.merge(evidence_requirement: other_source, deliverable_requirement: other_product) }
        let(:sibling) { other_request.merge(value: 'Checklist for the technical crew') }
        let(:dispute) { round_trip(observe(snapshot, sibling, event: 2, chat: other)) }

        it 'amends only the named need without deciding between two explicit claims' do
          peer = dispute[:entries].last
          episode = dispute[:episodes].last
          edit = work.merge(action: 'correct', ref: id, evidence_requirement: other_source)
          revised = round_trip(observe(dispute, edit, event: 3))
          expect(revised[:entries]).to contain_exactly(peer, include(value: work[:value], evidence_requirement: other_source,
                                                                     deliverable_requirement: product, review_requirement: challenge))
          expect(revised[:episodes]).to contain_exactly(episode, include(id: token(3)))
          expect(review(revised)[:facts]).to be_empty
          expect(review(revised)[:hypotheses]).to contain_exactly(include(id: peer[:id], evidence_ids: [token(2)]),
                                                                  include(evidence_ids: [token(3)]))
          expect(observe(revised, edit, event: 4)).to eq(revised)
          [id, peer[:id]].each do |held|
            result = described_class.observe(state: dispute, scope: scope, evidence_id: token(3), conversation: conversation,
                                             turn: { concepts: [edit] }, held_ids: [held])
            expect(result).to eq(dispute)
          end
        end

        it 'requires an explicit correction when the document list and requested product are both replaced' do
          [other_request, other_request.merge(deliverable_requirement: product.merge(format: 'draft'))].each do |change|
            expect(observe(snapshot, change, event: 2, chat: other)).to eq(snapshot)
            expect(observe(snapshot, change.merge(action: 'correct', ref: token('stale')), event: 2)).to eq(snapshot)
            changed = round_trip(observe(snapshot, change.merge(action: 'correct', ref: id), event: 2, chat: other))
            expect(review(changed)[:facts]).to contain_exactly(
              include(evidence_requirement: other_source, deliverable_requirement: change[:deliverable_requirement], evidence_ids: [token(2)])
            )
            expect(recall(changed, relevant_ids: [id])).to be_empty
          end
        end

        it 'preserves the competing claim and episode when an amendment changes only case, spacing or character width in the summary' do
          peer = dispute[:entries].last
          episode = dispute[:episodes].last
          variants = [work[:value].upcase, 'Checklist  for each rehearsal', 'Ｃhecklist for each rehearsal']
          variants.product([requirement, other_source]).each do |value, source|
            edit = work.merge(action: 'correct', ref: id, value: value, evidence_requirement: source)
            revised = round_trip(observe(dispute, edit, event: 3))
            expect(revised[:entries]).to contain_exactly(peer, include(value: value, evidence_requirement: source, deliverable_requirement: product))
            expect(revised[:episodes]).to contain_exactly(episode, include(id: token(3)))
            expect(review(revised)[:facts]).to be_empty
            expect(review(revised)[:hypotheses]).to contain_exactly(include(id: peer[:id]), include(evidence_ids: [token(3)]))
            expect(observe(revised, edit, event: 4)).to eq(revised)
          end
        end

        it 'still replaces the work when the correction adds an article or changes the request' do
          ['A checklist for each rehearsal', 'Prepare the rehearsal schedule'].each do |value|
            edit = work.merge(action: 'correct', ref: id, value: value, evidence_requirement: other_source)
            revised = round_trip(observe(dispute, edit, event: 3))
            expect(review(revised)[:facts]).to contain_exactly(include(value: value, evidence_requirement: other_source, evidence_ids: [token(3)]))
            expect(revised[:entries].first).not_to have_key(:deliverable_requirement)
          end
        end

        it 'allows independent scope, a new source alone and explicit settlement of the dispute' do
          scoped = observe(snapshot, other_request.merge(scope: 'standing'), event: 2)
          expect(review(scoped)[:facts]).to contain_exactly(include(id: id), include(scope: 'standing', evidence_requirement: other_source))
          changed = observe(snapshot, request.merge(evidence_requirement: other_source), event: 2)
          expect(review(changed)[:facts]).to contain_exactly(include(deliverable_requirement: product, evidence_requirement: other_source))
          selected = observe(dispute, work.merge(action: 'confirm', ref: id), event: 3)
          expect(review(selected)[:facts]).to contain_exactly(include(id: id, evidence_requirement: requirement))
          revised = work.merge(action: 'correct', ref: id, value: 'Use a single combined rehearsal plan')
          expect(review(observe(dispute, revised, event: 3))[:facts]).to contain_exactly(include(value: revised[:value]))
        end
      end

      it 'binds the exact product to the scoped identity and requires currently sufficient direct support' do
        %i[reordered replaced removed].each do |mutation|
          changed = round_trip(snapshot)
          row = changed[:entries].first
          row[:deliverable_requirement][:criteria].reverse! if mutation == :reordered
          row[:deliverable_requirement][:format] = 'draft' if mutation == :replaced
          row.delete(:deliverable_requirement) if mutation == :removed
          expect(described_class.valid?(state: changed, scope: scope)).to be(false)
        end
        latest = snapshot
        Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: { direct_threshold: 0.95 } } } }) do
          expect(described_class.valid?(state: latest, scope: scope)).to be(true)
          expect(review(latest)[:hypotheses].first).not_to have_key(:deliverable_requirement)
          expect(observe(nil, work.merge(deliverable_requirement: product))[:entries]).to be_empty
        end
      end

      it 'withholds changes during a hold and removes conditions on replacement or withdrawal' do
        update = work.merge(action: 'correct', ref: id, deliverable_requirement: product.merge(format: 'draft'))
        held = described_class.observe(state: snapshot, scope: scope, evidence_id: token(2), conversation: other,
                                       turn: { concepts: [update] }, held_ids: [id])
        expect(held).to eq(snapshot)
        replacement = observe(snapshot, work.merge(action: 'correct', ref: id, value: 'New work for a different venue'), event: 2)
        expect(Legion::JSON.dump(replacement)).not_to include('deliverable_requirement', 'review_requirement', 'evidence_requirement')
        %w[resolved rejected forgotten].each do |outcome|
          retired = described_class.feedback(state: snapshot, scope: scope, id: id, outcome: outcome, evidence_id: token(2))
          expect(retired).to include(entries: [], episodes: [])
        end
      end
    end

    context 'when the human explicitly asks for an independent challenge' do
      let(:challenge) { { kind: 'independent_challenge', claim: 'A second rehearsal prevents every lighting failure' } }
      let(:checked) { work.merge(review_requirement: challenge) }
      let(:both) { qualified.merge(review_requirement: challenge) }

      it 'binds the exact proposition to the scoped work, separately from its sources and original wording' do
        old = review(observe(nil, qualified))[:facts].first
        legacy = [scope, 'need', 'project', 'rehearsal', 'checklist for each rehearsal', token(1), requirement.values_at(:source, :references, :scope)]
        expect(old[:id]).to eq(token(Legion::JSON.dump(legacy)))
        snapshot = round_trip(observe(nil, both.merge(evidence: 'a transient quote'), content: 'the entire input'))
        item = review(snapshot)[:facts].fetch(0)
        expect(item).to include(review_requirement: challenge, evidence_requirement: requirement, source: 'explicit', evidence_ids: [token(1)])
        expect(item[:id]).not_to eq(old[:id])
        expect(recall(snapshot, relevant_ids: [item[:id]])).to contain_exactly(include(review_requirement: challenge))
        expect(described_class.recent(state: snapshot, scope: scope, conversation: conversation).first).not_to have_key(:review_requirement)
        expect(Legion::JSON.dump(snapshot)).not_to include('transient quote', 'entire input')
        item[:review_requirement][:claim].clear
        expect(review(snapshot)[:facts].first[:review_requirement]).to eq(challenge)
        expect(described_class.valid?(state: snapshot, scope: token('another project'))).to be(false)
      end

      it 'preserves a standalone challenge on a standing opportunity and keeps its UTF-8 byte limit' do
        exact = challenge.merge(claim: 'é' * 160)
        item = work.merge(kind: 'opportunity', scope: 'standing', review_requirement: exact)
        stored = round_trip(observe(nil, item))
        expect(review(stored)[:facts]).to contain_exactly(include(review_requirement: exact, scope: 'standing'))
        expect(review(stored)[:facts].first).not_to have_key(:evidence_requirement)
      end

      it 'rejects inferred, temporary, unsupported and nonhuman review instructions' do
        [{ kind: 'preference' }, { kind: 'interest' }, { source: 'inferred' }, { scope: 'turn' },
         { confidence: 0.79 }, { action: 'confirm' }].each do |change|
          expect(observe(nil, checked.merge(change))[:entries]).to be_empty
        end
        [{ role: 'assistant' }, { source_type: 'tool' }, { document: true }, { generated: true }, { replayed: true }].each do |metadata|
          expect(observe(nil, checked, **metadata)[:entries]).to be_empty
        end
        expect(observe(nil, checked, content: challenge[:claim])[:entries]).to be_empty
      end

      it 'rejects incomplete review, extra authority, raw proof and invalid labels before changing any work' do
        initial = observe(nil, qualified)
        invalid = [nil, {}, challenge.merge(kind: 'execute'), challenge.merge(grant: true), challenge.merge(tool: 'tool'),
                   challenge.merge(evidence: 'raw text'), challenge.merge(rating: 1), challenge.merge(citation_ids: [token(4)])]
        invalid.concat([nil, '', ' trailing ', "two\nlines", 'é' * 161, 'https://example.org', "\xff".b].map { |claim| challenge.merge(claim: claim) })
        invalid.each do |item|
          expect(observe(initial, qualified.merge(review_requirement: item), event: 2, chat: other)).to eq(initial)
        end
      end

      it 'does not replace a claim on ordinary corroboration or expose an unsupported requirement' do
        initial = round_trip(observe(nil, both))
        id = initial[:entries].first[:id]
        corroborated = observe(initial, work, event: 2, chat: other)
        expect(review(corroborated)[:facts]).to contain_exactly(
          include(id: id, review_requirement: challenge, evidence_requirement: requirement, evidence_ids: [token(1), token(2)])
        )
        Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: { direct_threshold: 0.95 } } } }) do
          expect(described_class.valid?(state: initial, scope: scope)).to be(true)
          expect(review(initial)[:facts]).to be_empty
          expect(review(initial)[:hypotheses].first).not_to have_key(:review_requirement)
          expect(observe(initial, checked.merge(review_requirement: challenge.merge(claim: 'Another claim')), event: 2)).to eq(initial)
        end
      end

      it 'changes the fact ID when either requirement changes without discarding the other one' do
        original = observe(nil, both)
        id = original[:entries].first[:id]
        revised = challenge.merge(claim: 'Two rehearsals cover the room lighting')
        shorter = requirement.merge(references: ['venue.md'])
        [checked.merge(review_requirement: revised), both.merge(review_requirement: revised, evidence_requirement: shorter),
         checked.merge(action: 'correct', ref: id, review_requirement: revised)].each do |update|
          changed = round_trip(observe(original, update, event: 2, chat: other))
          item = review(changed)[:facts].fetch(0)
          expect(item).to include(review_requirement: revised, evidence_requirement: requirement, evidence_ids: [token(2)])
          expect(item[:id]).not_to eq(id)
          expect(recall(changed, relevant_ids: [id])).to be_empty
          expect(observe(changed, update, event: 2, chat: other)).to eq(changed)
        end
        source_only = qualified.merge(action: 'correct', ref: id, evidence_requirement: shorter)
        corrected = observe(original, source_only, event: 3)
        expect(review(corrected)[:facts]).to contain_exactly(include(review_requirement: challenge, evidence_requirement: shorter))
        expect(corrected[:entries].first[:id]).not_to eq(id)
        changed_source = requirement.merge(source: 'substitute venue manual', references: ['temporary.md'])
        asserted = observe(original, qualified.merge(evidence_requirement: changed_source), event: 4)
        expect(review(asserted)[:facts]).to contain_exactly(include(review_requirement: challenge, evidence_requirement: changed_source))
        expect(asserted[:entries].first[:id]).not_to eq(id)
      end

      it 'rejects a tampered, transplanted or inferred review on restore' do
        initial = observe(nil, checked)
        %i[changed removed inferred].each do |mutation|
          altered = round_trip(initial)
          item = altered[:entries].first
          item[:review_requirement][:claim] = 'New claim' if mutation == :changed
          item.delete(:review_requirement) if mutation == :removed
          item[:evidence].first[:source] = 'inferred' if mutation == :inferred
          expect(described_class.valid?(state: altered, scope: scope)).to be(false)
        end
      end

      it 'holds reassertions until the owner decides and retires the old claim on correction or removal' do
        initial = round_trip(observe(nil, both))
        id = initial[:entries].first[:id]
        change = checked.merge(review_requirement: challenge.merge(claim: 'New claim'))
        [change, change.merge(kind: 'opportunity'), change.merge(action: 'correct', ref: id)].each do |update|
          expect(described_class.observe(state: initial, scope: scope, evidence_id: token(2), conversation: other,
                                         turn: { concepts: [update] }, held_ids: [id])).to eq(initial)
        end
        replaced = observe(initial, work.merge(action: 'correct', ref: id, value: 'A new product'), event: 2)
        expect(Legion::JSON.dump(replaced)).not_to include('review_requirement', 'evidence_requirement', id)
        %w[resolved rejected forgotten].each do |outcome|
          cleared = described_class.feedback(state: initial, scope: scope, id: id, outcome: outcome, evidence_id: token(3))
          expect(cleared).to include(entries: [], episodes: [])
          expect(Legion::JSON.dump(cleared)).not_to include(challenge[:claim], 'review_requirement')
        end
        removed = described_class.feedback(state: initial, scope: scope, id: id, outcome: 'forgotten', evidence_id: token(4), held_ids: [id])
        expect(removed).to include(entries: [], episodes: [])
      end
    end

    it 'round trips the exact source names and scope without a transcript or extra support' do
      accepted = round_trip(observe(nil, qualified))
      fact = review(accepted)[:facts].fetch(0)
      expect(fact).to include(evidence_requirement: requirement, evidence_ids: [token(1)])
      expect(fact[:id]).not_to eq(review(observe(nil, work))[:facts].first[:id])
      expect(observe(accepted, qualified)).to eq(accepted)
      expect(review(observe(accepted, work, event: 2))[:facts]).to contain_exactly(
        include(id: fact[:id], evidence_requirement: requirement, evidence_ids: [token(1)])
      )
      expect(described_class.valid?(state: accepted, scope: token('other account'))).to be(false)
      fact[:evidence_requirement][:references].clear
      expect(review(accepted)[:facts].first[:evidence_requirement]).to eq(requirement)
    end

    it 'declines weak source assertions on new and existing work while retaining ordinary hypotheses' do
      policy = { direct_threshold: 0.95 }
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: policy } } }) do
        %w[need opportunity].each do |kind|
          proposal = qualified.merge(kind: kind)
          expect(observe(nil, proposal)[:entries]).to be_empty
          expect(review(observe(nil, proposal.except(:evidence_requirement)))[:hypotheses]).to contain_exactly(include(kind: kind))

          established = round_trip(observe(nil, proposal.merge(confidence: 0.95)))
          weaker = proposal.merge(evidence_requirement: requirement.merge(source: 'stage manual', references: ['stage.md']))
          expect(observe(established, weaker, event: 2, chat: other)).to eq(established)
          expect(review(established)[:facts]).to contain_exactly(include(evidence_requirement: requirement))
        end
      end
    end

    it 'keeps previously recorded sources readable and removable when the confidence setting rises' do
      initial = round_trip(observe(nil, qualified))
      target = initial[:entries].first.fetch(:id)
      policy = { direct_threshold: 0.95 }
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: policy } } }) do
        expect(described_class.valid?(state: initial, scope: scope)).to be(true)
        pending = review(initial)
        expect(pending[:facts]).to be_empty
        expect(pending[:hypotheses].first).not_to have_key(:evidence_requirement)
        removed = described_class.feedback(state: initial, scope: scope, id: target, outcome: 'forgotten', evidence_id: token(2))
        expect(removed).to include(entries: [], episodes: [])
      end
      expect(review(initial)[:facts]).to contain_exactly(include(id: target, evidence_requirement: requirement))
    end

    it 'distinguishes a human request for evidence from an authorization to read a document' do
      no_name = requirement.merge(scope: 'work', references: [])
      result = review(observe(nil, qualified.merge(evidence_requirement: no_name)))
      expect(result[:facts]).to contain_exactly(include(evidence_requirement: no_name))
      invalid = [requirement.merge(grant: true), requirement.merge(scope: 'all'), requirement.merge(source: 'z' * 121),
                 requirement.merge(source: ''), requirement.merge(references: ['a' * 65]), requirement.merge(references: '../file'),
                 requirement.merge(references: Array.new(7) { |index| "label-#{index}" }),
                 requirement.merge(references: %w[one ONE]), requirement.merge(references: ['docs/private.txt']),
                 requirement.merge(references: ['https://example.org']), requirement.merge(references: ['../private']),
                 requirement.merge(evidence: 'full transcript')]
      invalid.each do |options|
        expect(observe(nil, qualified.merge(evidence_requirement: options))[:entries]).to be_empty
      end
    end

    it 'retains both documents, votes and withdrawal links when corroboration reorders or omits source labels' do
      retained = round_trip(observe(nil, qualified))
      id = review(retained)[:facts].first[:id]
      [requirement[:references].reverse, ['venue.md'], []].each do |labels|
        repeated = qualified.merge(evidence_requirement: requirement.merge(references: labels))
        state = round_trip(observe(retained, repeated, event: 2, chat: other))
        expect(review(state)[:facts]).to contain_exactly(
          include(id: id, evidence_requirement: requirement, evidence_ids: [token(1), token(2)])
        )
        expect(state[:episodes]).to contain_exactly(include(fact_ids: [id], id: token(1)), include(fact_ids: [id], id: token(2)))
        expect(observe(state, repeated, event: 2, chat: other)).to eq(state)
        expect(described_class.forget(state: state, scope: scope, id: id)).to include(entries: [], episodes: [])
      end
    end

    it 'retires outdated work for a new source, changed scope or explicit reduction of an evidence requirement' do
      accepted = round_trip(observe(nil, qualified))
      id = review(accepted)[:facts].first[:id]
      changes = [
        qualified.merge(evidence_requirement: requirement.merge(references: %w[venue.md safety.md lighting.md])),
        qualified.merge(evidence_requirement: requirement.merge(source: 'regional manuals')),
        qualified.merge(evidence_requirement: requirement.merge(scope: 'work')),
        qualified.merge(action: 'correct', ref: id, evidence_requirement: requirement.merge(references: ['venue.md']))
      ]
      changes.each do |change|
        state = round_trip(observe(accepted, change, event: 2, chat: other))
        revised = review(state)[:facts].fetch(0)
        expect(revised[:id]).not_to eq(id)
        expect(revised).to include(evidence_requirement: change[:evidence_requirement], evidence_ids: [token(2)])
        expect(state[:episodes]).to contain_exactly(include(id: token(2), fact_ids: [revised[:id]]))
        expect(observe(state, work.merge(action: 'forget', ref: id), event: 3)).to eq(state)
      end
    end

    it 'binds the requirement to the current fact and erases it on replacement or withdrawal' do
      earlier = round_trip(observe(nil, work))
      prior_id = review(earlier).dig(:facts, 0, :id)
      revised = round_trip(observe(earlier, qualified.merge(action: 'correct', ref: prior_id), event: 2))
      current = review(revised)[:facts].fetch(0)
      expect(current[:id]).not_to eq(prior_id)
      expect(current[:evidence_requirement]).to eq(requirement)
      expect(observe(revised, work.merge(action: 'forget', ref: prior_id), event: 3)).to eq(revised)
      forged = round_trip(revised)
      forged[:entries].first[:evidence_requirement][:source] = 'unrelated manual'
      expect(described_class.valid?(state: forged, scope: scope)).to be(false)
      replaced = observe(revised, work.merge(action: 'correct', ref: current[:id]), event: 4)
      expect(review(replaced)[:facts].first).not_to have_key(:evidence_requirement)
      removed = described_class.forget(state: revised, id: current[:id], scope: scope)
      expect(Legion::JSON.dump(removed)).not_to include('venue.md', 'safety.md', 'evidence_requirement')
    end

    it 'keeps presentation preferences and mandatory evidence on their respective claim types' do
      initial = round_trip(observe(nil, qualified.merge(approach: 'checklist')))
      first = review(initial)[:facts].first
      expect(first).not_to have_key(:approach)
      same = observe(initial, work.merge(approach: 'draft'), event: 2, chat: other)
      expect(review(same)[:facts]).to contain_exactly(include(id: first[:id], evidence_requirement: requirement))
      replacement = requirement.merge(references: ['new.md'])
      next_input = qualified.merge(approach: 'checklist', evidence_requirement: replacement)
      changed = observe(initial, next_input, event: 2, chat: other)
      expect(review(changed)[:facts].first[:id]).not_to eq(first[:id])
      expect(review(changed)[:facts].first[:evidence_requirement]).to eq(replacement)
      expect(observe(nil, qualified.merge(approach: 'checklist', kind: 'preference'))[:entries]).to be_empty
    end

    context 'while the owner is deciding whether to remove the item' do
      let(:initial) { round_trip(observe(nil, qualified)) }
      let(:id) { review(initial)[:facts].first[:id] }
      let(:holds) { Array.new(130) { |index| token("goal-#{index}") } + [id] }

      def held_observation(prior, *rows, held: holds, event: 2)
        described_class.observe(state: prior, scope: scope, evidence_id: token(event), conversation: other,
                                turn: { concepts: rows, relevant_ids: [id] }, held_ids: held)
      end

      it 'preserves the decision target across reassertions, renamed sources and alternate interpretations' do
        revised = qualified.merge(evidence_requirement: requirement.merge(references: ['new.md']))
        [revised, revised.merge(kind: 'opportunity'), revised.merge(topic: '  REHEARSAL '),
         work.merge(action: 'correct', ref: id), work.merge(action: 'resolved', ref: id),
         work.merge(action: 'forget', ref: id)].each do |proposal|
          expect(held_observation(initial, proposal)).to eq(initial)
        end
        unheld = held_observation(initial, revised, held: [])
        expect(review(unheld)[:facts].first[:id]).not_to eq(id)
      end

      it 'continues unrelated learning without letting pressure evict a held record' do
        policy = { max_entries: 2, inference_window: 1 }
        Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: policy } } }) do
          updated = held_observation(initial, work, claim)
          expect(updated[:entries].size).to eq(2)
          pressure = held_observation(updated, claim.merge(topic: 'Another topic'), event: 3)
          expect(pressure[:entries].first).to eq(initial[:entries].first)
          expect(pressure[:entries].last[:topic]).to eq('Another topic')
          saturated = pressure[:entries].map { |row| row[:id] }
          blocked = held_observation(pressure, claim.merge(topic: 'New topic'), held: saturated, event: 4)
          expect(blocked).to eq(pressure)
        end
      end

      it 'protects held inferences past expiration and allows owner removal only by exact ID' do
        tentative = observe(nil, work.merge(source: 'inferred'))
        target = tentative[:entries].first[:id]
        Legion::Settings.with_overlay(extensions: { agentic: { memory: { partner_knowledge: { inference_window: 1 } } } }) do
          retained = held_observation(tentative, claim, held: [target])
          expect(retained[:entries].first).to eq(tentative[:entries].first)
          scope_args = { state: retained, scope: scope, id: target, held_ids: [target], evidence_id: token(3) }
          expect(described_class.feedback(**scope_args, outcome: 'confirmed')).to eq(retained)
          removed = described_class.feedback(**scope_args, outcome: 'forgotten')
          expect(removed[:entries]).to contain_exactly(include(topic: claim[:topic]))
          expect(removed[:episodes].flat_map { |row| row[:fact_ids] }).not_to include(target)
        end
      end
    end

    it 'never turns inferred, unrelated or third-party data into an explicit requirement' do
      [qualified.merge(source: 'inferred'), qualified.merge(kind: 'interest'), qualified.merge(kind: 'preference'),
       qualified.merge(confidence: 0.6)].each do |candidate|
        expect(observe(nil, candidate)[:entries]).to be_empty
      end
      expect(observe(nil, qualified, role: 'assistant')[:entries]).to be_empty
      expect(observe(nil, qualified, source_type: :tool)[:entries]).to be_empty
    end
  end

  describe 'live learning policy' do
    let(:settings) { Legion::Extensions::Agentic::Memory.default_settings }

    before do
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: settings })
    end

    it 'keeps a reviewed approach readable under stricter thresholds and honors direct withdrawal' do
      original = round_trip(observe(nil, claim.merge(approach: 'comparison')))
      expect(review(original)[:facts]).to contain_exactly(include(approach: 'comparison'))
      settings[:partner_knowledge][:direct_threshold] = 0.95
      expect(described_class.valid?(state: original, scope: scope)).to be(true)
      expect(review(original)[:facts]).to be_empty
      expect(review(original)[:hypotheses]).to contain_exactly(include(reason: 'needs_confirmation'))
      expect(recall(original, topic: claim[:topic])).to be_empty
      removed = observe(original, claim.merge(action: 'forget'), event: 2)
      expect(removed[:entries]).to be_empty
      settings[:partner_knowledge][:direct_threshold] = 0.9
      expect(review(original)[:facts]).to contain_exactly(include(approach: 'comparison'))
    end

    it 'counts independent evidence using the configured confidence and minimum support' do
      inference = claim.merge(source: 'inferred', confidence: 0.82)
      twice = observe(observe(nil, inference), inference, event: 2, chat: other)
      expect(review(twice)[:facts].size).to eq(1)
      settings[:partner_knowledge][:support_threshold] = 0.83
      expect(review(twice)[:facts]).to be_empty
      settings[:partner_knowledge].merge!(support_threshold: 0.8, support_count: 3)
      expect(review(twice)[:facts]).to be_empty
      repeated = observe(twice, inference, event: 3, chat: other)
      expect(review(repeated)[:facts]).to be_empty
      third = observe(repeated, inference, event: 4, chat: token('third chat'))
      expect(review(round_trip(third))[:facts].size).to eq(1)
    end

    it 'keeps one qualifying vote per conversation when a tentative assertion repeats the same claim' do
      inference = claim.merge(source: 'inferred', confidence: 0.75)
      tentative = claim.merge(confidence: 0.79)
      supported = observe(observe(nil, inference), inference, event: 2, chat: other)
      repeated = round_trip(observe(supported, tentative, event: 3))
      expect(review(repeated)[:facts]).to contain_exactly(include(source: 'inferred', evidence_ids: [token(1), token(2)]))
      expect(recall(repeated, topic: claim[:topic])).to contain_exactly(include(value: claim[:value]))
      expect(observe(repeated, tentative, event: 3)).to eq(repeated)

      upgraded = observe(repeated, claim, event: 4)
      expect(review(upgraded)[:facts]).to contain_exactly(include(source: 'explicit', evidence_ids: [token(2), token(4)]))
      expect(observe(upgraded, claim.merge(action: 'forget'), event: 5)[:entries]).to be_empty
    end

    it 'admits a qualifying vote after a tentative assertion without giving a repeated conversation two votes' do
      inference = claim.merge(source: 'inferred', confidence: 0.75)
      tentative = claim.merge(confidence: 0.79)
      first = observe(observe(nil, tentative), inference, event: 2)
      expect(review(first)[:facts]).to be_empty
      expect(review(first)[:hypotheses]).to contain_exactly(include(evidence_ids: [token(2)]))
      supported = round_trip(observe(first, inference, event: 3, chat: other))
      expect(review(supported)[:facts]).to contain_exactly(include(evidence_ids: [token(2), token(3)]))
    end

    it 'preserves eligible support before tentative evidence when trimming a full record' do
      settings[:partner_knowledge].merge!(max_evidence: 2, support_threshold: 0.74)
      inference = claim.merge(source: 'inferred', confidence: 0.74)
      supported = observe(observe(nil, inference), inference, event: 2, chat: other)
      repeated = round_trip(observe(supported, claim.merge(confidence: 0.79), event: 3, chat: token('third chat')))
      expect(review(repeated)[:facts]).to contain_exactly(include(evidence_ids: [token(1), token(2)]))
      settings[:partner_knowledge][:support_threshold] = 0.75
      expect(review(repeated)[:facts]).to be_empty
      latest = observe(repeated, claim.merge(confidence: 0.79), event: 4, chat: token('fourth chat'))
      expect(review(latest)[:hypotheses]).to contain_exactly(include(evidence_ids: [token(2), token(4)]))
    end

    it 'distinguishes eligible support for inferred work from the full withdrawal history' do
      %w[need opportunity].each do |kind|
        inference = claim.merge(kind: kind, source: 'inferred', confidence: 0.86)
        initial = observe(nil, inference)
        expect(review(initial)[:hypotheses].first).not_to have_key(:support_ids)
        observed = observe(initial, inference, event: 2, chat: other)
        observed = observe(observed, inference.merge(confidence: 0.72), event: 3, chat: token('third'))
        observed = observe(observed, inference.merge(source: 'explicit', confidence: 0.79), event: 4, chat: token('fourth'))
        saved = round_trip(observed)
        ids = (1..4).map { |event| token(event) }
        settings[:partner_knowledge][:support_threshold] = 0.70
        expect(review(saved)[:facts]).to contain_exactly(include(evidence_ids: ids, support_ids: ids.first(3)))
        settings[:partner_knowledge][:support_threshold] = 0.80
        expect(review(saved)[:facts]).to contain_exactly(include(evidence_ids: ids, support_ids: ids.first(2)))
        expect(round_trip(saved)).to eq(observed)

        confirmed = described_class.feedback(state: saved, scope: scope, id: saved[:entries].first[:id],
                                             outcome: 'confirmed', evidence_id: token(5))
        expect(review(confirmed)[:facts].first).not_to have_key(:support_ids)
      end
    end

    it 'keeps the new work evidence field out of preferences and interests' do
      %w[preference interest].each do |kind|
        inference = claim.merge(kind: kind, source: 'inferred')
        observed = observe(observe(nil, inference), inference, event: 2, chat: other)
        expect(review(observed)[:facts].fetch(0)).not_to have_key(:support_ids)
      end
    end

    it 'applies smaller retention limits on accepted writes without weakening the replay check' do
      original = observe(nil, claim.merge(topic: 'tentative', source: 'inferred'))
      4.times { |i| original = observe(original, claim, event: i + 2, chat: token("chat #{i}")) }
      original = round_trip(observe(original, claim.merge(topic: 'alternative'), event: 6))
      expect(original[:episodes].size).to eq(6)
      expect(original[:entries].size).to eq(3)

      settings[:partner_knowledge].merge!(max_entries: 2, max_evidence: 2, max_episodes: 1, inference_window: 1)
      expect(described_class.valid?(state: original, scope: scope)).to be(true)
      expect(review(original)[:facts].size).to eq(2)
      expect(observe(original, claim, event: 3)).to eq(original)
      updated = observe(original, claim, event: 7)
      expect(updated[:episodes].size).to eq(1)
      expect(updated[:entries].size).to eq(2)
      expect(updated[:entries].last[:evidence].size).to eq(2)
      expect(updated[:seen].size).to eq(7)
      expect(review(updated)[:hypotheses]).to be_empty
      expect(observe(updated, claim, event: 1)).to eq(updated)
      expect(described_class.valid?(state: round_trip(updated), scope: scope)).to be(true)
    end

    it 'calibrates topic and multi-cue questions without changing grounding or admitting a weak match' do
      input = { state: observe(nil, claim.merge(source: 'inferred')), scope: scope, conversation: conversation }
      topic = { topic: claim[:topic] }
      cues = { cues: claim[:cues] }
      first = described_class.hypotheses(**input, turn: topic).first
      expect(first.fetch(:relevance)).to eq(0.95)
      expect(described_class.hypotheses(**input, turn: cues).first.fetch(:relevance)).to eq(0.8)
      settings[:partner_knowledge].merge!(topic_relevance: 0.7, cue_relevance: 0.4)
      expect(described_class.hypotheses(**input, turn: topic)).to contain_exactly(include(id: first[:id], relevance: 0.7))
      expect(described_class.hypotheses(**input, turn: cues)).to contain_exactly(include(id: first[:id], relevance: 0.4))
      expect(described_class.hypotheses(**input, turn: { relevant_ids: [first[:id]] })).to contain_exactly(include(relevance: 1.0))
      expect(described_class.hypotheses(**input, turn: { cues: claim[:cues].first(1) })).to be_empty
      expect(described_class.hypotheses(**input, turn: {})).to be_empty
      expect(described_class.hypotheses(**input, turn: topic.merge(relevant_ids: []))).to be_empty
    end

    it 'reads separate defaults for recall, confirmation and conversational context' do
      items = [claim, claim.merge(topic: 'batch'), claim.merge(topic: 'third', source: 'inferred'),
               claim.merge(topic: 'fourth', source: 'inferred')]
      input = { state: observe(nil, *items), scope: scope, conversation: conversation, turn: { cues: claim[:cues] } }
      settings[:partner_knowledge].merge!(recall_limit: 1, hypothesis_limit: 2, recent_limit: 3)
      expect(described_class.recall(**input).size).to eq(1)
      expect(described_class.recall(**input, limit: 2).size).to eq(2)
      expect(described_class.hypotheses(**input).size).to eq(2)
      expect(described_class.recent(**input).size).to eq(3)
    end
  end

  it 'normalizes open Unicode cues and ranks older matching evidence ahead of newer unrelated facts' do
    newer = claim.merge(topic: '発電量', value: '季節別に比較', cues: %w[太陽光])
    updated = round_trip(observe(state, newer, event: 2, chat: other))
    expect(recall(updated, cues: %w[GRÁFICOS 比較]).first).to include(id: fact[:id], value: claim[:value])
    expect(recall(updated, topic: '発電量').first[:value]).to eq('季節別に比較')
    expect(recall(updated, cues: ['発電'])).to be_empty
    expect(recall(updated, cues: ['visuales'])).to be_empty
    expect(recall(updated, relevant_ids: [fact[:id]], topic: '発電量').map { |row| row[:topic] }).to eq([claim[:topic]])
    expect(recall(updated, cues: ['thermostat'])).to be_empty
    expect(recall(updated)).to be_empty
  end

  it 'does not bring an orchestral checklist into an unrelated meal query through a shared preposition' do
    music = claim.merge(kind: 'opportunity', source: 'inferred', scope: 'standing', topic: 'cañas del oboe',
                        value: 'Revisión de las cañas con el atril antes del ensayo', cues: %w[viernes orquesta ensayo])
    prior = observe(nil, music)
    id = review(prior)[:hypotheses].first[:id]
    supported = observe(prior, music.merge(ref: id, cues: ['oboe']), event: 2, chat: other)
    dinner = { topic: 'cena con arroz y champiñones', cues: %w[cena arroz champiñones], relevant_ids: [], concepts: [] }

    expect(review(supported)[:facts].size).to eq(1)
    expect(recall(supported, chat: token('new chat'), **dinner)).to be_empty
    expect(recall(supported, **dinner.except(:relevant_ids))).to be_empty
    expect(recall(supported, cues: %w[viernes arroz])).to be_empty
    expect(recall(supported, chat: other, cues: %w[viernes viernes])).to be_empty
    expect(recall(supported, relevant_ids: [id])).to contain_exactly(include(id: id))
  end

  it 'treats reviewed references as authoritative even when a stored topic, several cues or a previous episode match' do
    query = { topic: claim[:topic], cues: claim[:cues], follow_up: true }
    expect(recall(state, **query)).to contain_exactly(include(id: fact[:id]))
    [[], nil, [token('missing')], ['invalid']].each do |refs|
      expect(recall(state, **query, relevant_ids: refs)).to be_empty
    end

    pending = observe(nil, claim.merge(source: 'inferred'))
    expect(described_class.hypotheses(state: pending, scope: scope, conversation: conversation, turn: query.merge(relevant_ids: []))).to be_empty
    expect(described_class.recent(state: pending, scope: scope, conversation: conversation, turn: query.merge(relevant_ids: []))).to be_empty
    expect(described_class.recent(state: pending, scope: scope, conversation: other)).to be_empty
  end

  it 'admits only newly supported evidence for the exact input and thread alongside reviewed IDs' do
    new_claim = claim.merge(topic: '製造工程', value: '追跡可能な検査', cues: %w[検査 工程])
    observed = observe(state, new_claim, event: 2, relevant_ids: [fact[:id]])
    query = { relevant_ids: [], input_id: token(2), cues: claim[:cues] }

    expect(recall(observed, **query)).to contain_exactly(include(topic: new_claim[:topic]))
    expect(recall(observed, **query, chat: other)).to be_empty
    expect(recall(observed, **query, input_id: token(1))).to be_empty
    expect(recall(observed, **query, input_id: token(3))).to be_empty
    expect(recall(observed, **query, relevant_ids: [fact[:id]]).map { |row| row[:topic] })
      .to eq([claim[:topic], new_claim[:topic]])

    pending = observe(nil, new_claim.merge(source: 'inferred'), event: 2)
    prompt = described_class.hypotheses(state: pending, scope: scope, conversation: conversation, turn: query)
    expect(prompt).to contain_exactly(include(topic: new_claim[:topic], reason: 'needs_confirmation'))
    expect(recall(pending, **query)).to be_empty
  end

  it 'keeps inferred data out of guidance until separate conversations support the same observation' do
    inferred = claim.merge(source: 'inferred', confidence: 0.76)
    first = observe(nil, inferred, inferred)
    repeated = observe(first, inferred, event: 2)
    expect(review(repeated)[:facts]).to be_empty
    expect(review(repeated)[:hypotheses].first[:evidence_ids]).to eq([token(1)])
    expect(recall(repeated, cues: claim[:cues])).to be_empty
    expect(observe(repeated, inferred, event: 1, chat: other)).to eq(repeated)
    confirmed = observe(round_trip(repeated), inferred, event: 3, chat: other)
    expect(recall(confirmed, cues: claim[:cues]).first).to include(source: 'inferred', evidence_ids: [token(1), token(3)])
  end

  it 'offers relevant hypotheses only to the separate confirmation path, never as established facts' do
    draft = observe(nil, claim.merge(confidence: 0.66))
    expect(described_class.hypotheses(state: draft, scope: scope, conversation: conversation, turn: { cues: ['unrelated'] })).to be_empty
    question = described_class.hypotheses(state: draft, scope: scope, conversation: conversation, turn: { topic: claim[:topic] }).first
    expect(question).to include(evidence_count: 1, reason: 'needs_confirmation')
    expect(question[:domain]).to match(/\A[0-9a-f]{64}\z/)
    expect(question[:relevance]).to be > 0.8
    expect(recall(draft, relevant_ids: [question[:id]])).to be_empty
    revised = described_class.feedback(
      state: draft, scope: scope, conversation: conversation, outcome: 'confirmed', id: question[:id], evidence_id: token('approved')
    )
    expect(recall(revised, relevant_ids: [question[:id]]).first[:id]).to eq(question[:id])
  end

  it 'will not overthrow a direct statement with inference or quietly pick one of two conflicting assertions' do
    other_value = claim.merge(value: 'Comparaciones en tablas')
    expect(observe(state, other_value.merge(source: 'inferred'), event: 2)).to eq(state)
    conflict = observe(state, other_value, event: 3)
    expect(review(conflict)[:facts]).to be_empty
    expect(review(conflict)[:hypotheses].map { |row| row[:reason] }).to eq(%w[conflicting_values conflicting_values])
    expect(observe(conflict, claim.merge(action: 'forget'), event: 4)).to eq(conflict)
    confirmed = observe(conflict, claim.merge(action: 'confirm', ref: fact[:id]), event: 4)
    expect(review(confirmed)[:facts].first[:id]).to eq(fact[:id])
    expect(review(confirmed)[:hypotheses]).to be_empty
  end

  describe 'reviewed work approach' do
    let(:preference) do
      claim.merge(topic: '展示資料の作り方', value: '候補を並べて違いを確認', cues: %w[展示 違い])
    end

    it 'preserves each reviewed category regardless of language and never guesses from the words' do
      %w[comparison checklist draft diagnostic_questions].each do |approach|
        snapshot = round_trip(observe(nil, preference.merge(approach: approach)))
        expect(described_class.valid?(state: snapshot, scope: scope)).to be(true)
        entry = review(snapshot)[:facts].first
        expect(entry).to include(approach: approach, source: 'explicit', value: preference[:value])
        expect(recall(snapshot, relevant_ids: [entry[:id]]).first).to include(approach: approach)
      end
      old = observe(nil, preference.merge(value: 'Checklist or comparison'))
      expected = token(Legion::JSON.dump([scope, 'preference', 'project', preference[:topic], 'checklist or comparison', token(1)]))
      expect(review(round_trip(old))[:facts].first[:id]).to eq(expected)
      expect(review(old)[:facts].first).not_to have_key(:approach)
    end

    it 'ignores untyped, tentative, inferred and non-preference labels, including repeated guesses' do
      [nil, '', 'unknown', 'comparison script', :draft].each do |label|
        expect(observe(nil, preference.merge(approach: label))).to eq(observe(nil, preference))
      end
      labeled = preference.merge(approach: 'comparison')
      [{ kind: 'interest' }, { kind: 'need' }, { kind: 'opportunity' }, { confidence: 0.79 }, { source: 'inferred' }].each do |attributes|
        snapshot = observe(nil, labeled.merge(attributes))
        repeated = observe(snapshot, labeled.merge(attributes), event: 2, chat: other)
        expect(repeated[:entries].first).not_to have_key(:approach)
        expect(review(repeated).values_at(:facts, :hypotheses).flatten).to all(satisfy { |entry| !entry.key?(:approach) })
      end
    end

    it 'does not leak a disputed category through a tentative projection or attach an unreviewed category on confirmation' do
      first = observe(nil, preference.merge(approach: 'comparison'))
      conflicted = observe(first, preference.merge(value: '優先順位の一覧', approach: 'checklist'), event: 2)
      expect(review(conflicted)[:facts]).to be_empty
      expect(review(conflicted)[:hypotheses].size).to eq(2)
      expect(review(conflicted)[:hypotheses]).to all(satisfy { |entry| !entry.key?(:approach) })

      tentative = observe(nil, preference.merge(source: 'inferred', approach: 'checklist'))
      id = review(tentative)[:hypotheses].first[:id]
      confirmed = observe(tentative, preference.merge(action: 'confirm', approach: 'draft', ref: id), event: 2)
      expect(review(confirmed)[:facts].first).not_to have_key(:approach)
    end

    it 'drops the previous label on a correction unless a new reviewed category was supplied' do
      initial = observe(nil, preference.merge(approach: 'comparison'))
      id = review(initial)[:facts].first[:id]
      corrected = described_class.feedback(state: initial, scope: scope, id: id, outcome: 'corrected',
                                           replacement: '順番に記載', evidence_id: token(2))
      expect(review(corrected)[:facts].first).not_to have_key(:approach)
      explicit = preference.merge(action: 'correct', ref: id, value: '優先順位の一覧', approach: 'checklist')
      revised = observe(initial, explicit, event: 3)
      current = review(round_trip(revised))[:facts].first
      expect(current[:approach]).to eq('checklist')
      expect(current[:id]).not_to eq(id)
      %w[forget reject].each do |action|
        withdrawn = observe(revised, preference.merge(action: action, ref: current[:id]), event: 4)
        expect(review(withdrawn)[:facts]).to be_empty
        expect(Legion::JSON.dump(withdrawn)).not_to include('checklist')
      end
    end

    it 'rotates the ID on new typed evidence and rejects tampering with the persisted category or its support' do
      untyped = observe(nil, preference)
      typed = observe(untyped, preference.merge(approach: 'draft'), event: 2)
      expect(review(typed)[:facts].first[:id]).not_to eq(review(untyped)[:facts].first[:id])
      expect(review(typed)[:facts].first[:evidence_ids]).to eq([token(2)])

      ['run', 'comparison', nil].each do |label|
        changed = round_trip(typed)
        changed[:entries].first[:approach] = label
        expect(described_class.valid?(state: changed, scope: scope)).to be(false)
      end
      changed = round_trip(typed)
      changed[:entries].first[:evidence].first[:source] = 'inferred'
      expect(described_class.valid?(state: changed, scope: scope)).to be(false)
    end
  end

  it 'changes the ID on correction, rejects stale replays and forgets content, cues and episode references' do
    correction = claim.merge(action: 'correct', ref: fact[:id], value: 'Tablas por categoría', cues: ['tablas'])
    corrected = observe(state, correction, event: 2)
    expect(observe(corrected, correction, event: 3)).to eq(corrected)
    expect(observe(corrected, claim, event: 1)).to eq(corrected)
    expect(recall(corrected, relevant_ids: [fact[:id]])).to be_empty
    new_fact = review(round_trip(corrected))[:facts].first
    expect(new_fact[:id]).not_to eq(fact[:id])
    expect(new_fact[:evidence_ids]).to eq([token(2)])
    expect(Legion::JSON.dump(corrected)).not_to include(claim[:value], 'gráficos', fact[:id])
    remaining = described_class.forget(state: corrected, scope: scope, id: new_fact[:id])
    expect(review(remaining)).to eq(facts: [], hypotheses: [], episodes: [])
    expect(Legion::JSON.dump(remaining)).not_to include(new_fact[:value], new_fact[:id])
  end

  it 'only accepts a direct and well-formed revision in the same project' do
    corrected = described_class.feedback(state: state, scope: scope, id: fact[:id],
                                         outcome: 'corrected', replacement: 'فحص الرسوم', evidence_id: token(2))
    expect(review(corrected)[:facts].first[:value]).to eq('فحص الرسوم')
    expect(described_class.feedback(state: corrected, scope: scope, id: fact[:id],
                                    outcome: 'rejected', evidence_id: token(3))).to eq(corrected)
    changes = [{ ref: token('other project') }, { source: 'inferred' }, { confidence: 0.1 }, { scope: 'turn' }, { scope: 'standing' }]
    changes.each do |change|
      expect(observe(state, claim.merge(action: 'forget', ref: fact[:id]).merge(change), event: 3)).to eq(state)
    end
  end

  it 'prevents inferred resurrection after rejection or resolution while allowing an explicit new request' do
    need = claim.merge(kind: 'need')
    prior = observe(nil, need)
    id = review(prior)[:facts].first[:id]
    %w[rejected resolved].each do |outcome|
      removed = described_class.feedback(state: prior, scope: scope, id: id, outcome: outcome, evidence_id: token(2))
      expect(review(removed)[:facts]).to be_empty
      expect(observe(removed, need.merge(source: 'inferred'), event: 3)).to eq(removed)
      renewed = observe(removed, need, event: 4)
      expect(review(renewed)[:facts].first[:id]).not_to eq(id)
    end
  end

  it 'retains bounded conversational referents without treating relevance as fresh evidence' do
    fresh = claim.merge(topic: '工作负载', value: '优先测试', cues: %w[工作])
    current = observe(state, fresh, event: 2, chat: other)
    expect(described_class.recent(state: current, scope: scope, conversation: conversation, limit: 1).first).to include(id: fact[:id], source: 'explicit')
    prior = described_class.recent(state: current, scope: scope, conversation: conversation, limit: 1, turn: { cues: ['工作'] })
    expect(prior.first[:topic]).to eq('工作负载')
    expect(recall(current, follow_up: true).first[:id]).to eq(fact[:id])
    expect(recall(current, follow_up: true, chat: token('new conversation'))).to be_empty
    mentioned = observe(current, event: 3, chat: other, relevant_ids: [fact[:id]])
    expect(recall(mentioned, chat: other, follow_up: true).first).to include(id: fact[:id], evidence_ids: [token(1)])
    expect(recall(mentioned, concepts: [claim.merge(scope: 'turn')], cues: claim[:cues])).to be_empty
  end

  it 'does not retain raw inputs or permit credentials, quoted text, markup or control characters as labels' do
    sample = observe(nil, claim.merge(evidence: 'raw utterance', extra: 'attachment'), content: 'transcript')
    expect(Legion::JSON.dump(sample)).not_to include('raw utterance', 'attachment', 'transcript')
    ["line\nbreak", '“quoted”', 'https://example.org', 'user@example.org', 'api_key: example', '<xml>', 'x' * 321,
     "\xFF".b, Float::NAN, nil].each do |value|
      expect(described_class.valid_value?(value: value)).to be(false)
      expect(review(observe(nil, claim.merge(value: value)))[:facts]).to be_empty
    end
    expect(review(observe(nil, claim.merge(evidence: claim[:value])))[:facts]).to be_empty
    expect(review(observe(nil, claim, content: "#{claim[:value]}!"))[:facts]).to be_empty
    expect(described_class.valid_value?(value: 'Рабочая область')).to be(true)
  end

  it 'does not learn from unrelated sources, replay, or temporary instructions' do
    %i[incognito quoted forwarded document attachment attachments sensitive internal replayed tool_call_id generated system_generated].each do |flag|
      expect(review(observe(nil, claim, flag => true))[:facts]).to be_empty
    end
    expect(review(observe(nil, claim, role: 'assistant'))[:facts]).to be_empty
    expect(review(observe(nil, claim.merge(scope: 'turn')))[:facts]).to be_empty
    expect(review(observe(nil, claim.merge(confidence: Float::INFINITY)))[:facts]).to be_empty
  end

  it 'rejects cross-owner transplants, unknown snapshot fields and duplicate evidence before recall' do
    wrong = token('other scope')
    expect(described_class.valid?(state: nil, scope: scope)).to be(true)
    expect(described_class.valid?(state: state, scope: wrong)).to be(false)
    expect(described_class.valid?(state: state.merge(scope: wrong), scope: wrong)).to be(false)
    expect(described_class.review(state: state, scope: wrong)[:facts]).to be_empty
    expect(described_class.valid?(state: state.merge(raw: 'extra'), scope: scope)).to be(false)
    expect { described_class.forget(state: state, scope: wrong, id: fact[:id]) }
      .to raise_error(Legion::Extensions::Agentic::Memory::PartnerKnowledge::InvalidState)
    tampered = round_trip(state)
    tampered[:entries][0][:evidence] *= 2
    expect(described_class.valid?(state: tampered, scope: scope)).to be(false)
    expect(recall(tampered, topic: claim[:topic])).to be_empty
  end

  it 'keeps input and returned projections independent and remains deterministic after JSON hydration' do
    original = round_trip(state)
    replay = observe(nil, claim)
    expect(replay).to eq(state)
    claim[:cues] << 'extra'
    fact[:value].replace('changed')
    reviewed = review(state)
    reviewed[:episodes].clear
    expect(state).to eq(original)
    expect(described_class.valid?(state: original, scope: scope)).to be(true)
  end

  it 'bounds topic, evidence, history and recall sizes and retires old unsupported information' do
    current = observe(nil, claim.merge(source: 'inferred'))
    count = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_SEEN + 1
    count.times do |index|
      current = observe(current, claim.merge(topic: 'maintenance'), event: index + 2, chat: token("conversation #{index}"))
    end
    expect(review(current)[:hypotheses]).to be_empty
    expect(current[:entries].first[:evidence].size).to eq(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_EVIDENCE)
    54.times { |i| current = observe(current, claim.merge(topic: "batch #{i}"), event: i + 200) }
    expect(current[:entries].size).to eq(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_ENTRIES)
    expect(current[:episodes].size).to eq(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_EPISODES)
    expect(current[:seen].size).to eq(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_SEEN)
    expect(described_class.valid?(state: round_trip(current), scope: scope)).to be(true)
    expect(described_class.recall(state: current, scope: scope, conversation: conversation, limit: 999,
                                  turn: { cues: claim[:cues] }).size).to eq(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CONCEPTS)
  end
end
