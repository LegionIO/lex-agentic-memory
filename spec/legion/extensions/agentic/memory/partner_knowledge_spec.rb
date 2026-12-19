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
