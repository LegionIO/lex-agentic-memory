# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Client, 'scoped receipt retries' do
  include_context 'with local memory SQLite'

  let(:client) { described_class.new }
  let(:scope) { { identity: 'alice', agent_id: 'one' } }
  let(:owner) { { identity: 'alice', generation: 'a' * 64, context_key: 'global' } }
  let(:token) { Digest::SHA256.hexdigest(Legion::JSON.dump(%w[input conversation turn])) }
  let(:observed) { Time.utc(2025, 3, 4).to_i }
  let(:interaction) do
    {
      **scope,
      type: :episodic, receipt_id: token, occurred_at: observed,
      domain_tags: %w[partner_interaction api partner:alice],
      content_payload: owner.merge(event_id: token, channel: :api, conversation_id: 'conversation', exchange_id: 'turn',
                                   direct_address: true, interaction_type: :text, bond_role: :partner, emotional_context: { valence: 0.5 })
    }
  end
  let(:correction) do
    {
      **scope,
      type: :episodic, receipt_id: 'f' * 64, domain_tags: %w[correction partner:alice],
      content_payload: owner.merge(feedback_id: 'feedback', advisory_id: 'advisory', corrected_constraint: { length: :brief })
    }
  end

  it 'retains the accepted clock across a retry without transient bond and emotional state' do
    written = client.store_trace(**interaction)
    expect(written).to include(success: true, stored: true, durable: true, replayed: false)
    retry_input = Legion::JSON.load(Legion::JSON.dump(interaction))
    retry_input[:content_payload] = retry_input[:content_payload].except(:emotional_context, :bond_role)
    reader = described_class.new
    expect(reader.store_trace(**retry_input)).to include(replayed: true, trace_id: written[:trace_id], stored: true)
    retained = reader.trace(**scope, trace_id: written[:trace_id]).fetch(:trace)
    expect(retained[:content_payload]).to include(bond_role: 'partner', emotional_context: { valence: 0.5 })
    expect(reader.contact_pattern(**owner, agent_id: 'one')).to include(sample_count: 1, last_contact_at: Time.at(observed).utc)
    expect(reader.retrieve_by_type(**scope, type: :episodic)).to include(count: 1)
  end

  it 'acknowledges a retried correction once and rejects changed content for the same occurrence' do
    first = client.store_trace(**correction)
    expect(first).to include(success: true, durable: true, replayed: false)
    retry_input = Legion::JSON.load(Legion::JSON.dump(correction))
    expect(described_class.new.store_trace(**retry_input)).to include(success: true, trace_id: first[:trace_id], replayed: true)
    changed = correction[:content_payload].merge(corrected_constraint: { length: :detailed })
    conflict = client.store_trace(**correction, content_payload: changed)
    expect(conflict).to include(success: false, stored: false, reason: :receipt_conflict)
    expect(conflict).not_to have_key(:trace_id)
    expect(client.trace(**scope, trace_id: first[:trace_id]).dig(:trace, :content_payload, :corrected_constraint)).to eq(length: 'brief')
    expect(client.store_trace(**correction, content_payload: changed.merge(feedback_id: 'another'), receipt_id: 'b' * 64))
      .to include(success: true, replayed: false)
    expect(client.retrieve_by_type(**scope, type: :episodic)).to include(count: 2)
  end

  it 'binds receipt IDs to the purpose, exact owner, agent, generation and context' do
    payload = interaction.fetch(:content_payload)
    requests = [
      interaction, interaction.merge(agent_id: 'two'),
      interaction.merge(identity: 'alice:a', domain_tags: %w[partner_interaction api partner:alice:a], content_payload: payload.merge(identity: 'alice:a')),
      interaction.merge(content_payload: payload.merge(generation: "#{'a' * 63}b")),
      interaction.merge(content_payload: payload.merge(context_key: 'b' * 64)), correction.merge(receipt_id: token)
    ]
    ids = requests.map { |request| client.store_trace(**request).fetch(:trace_id) }
    expect(ids.uniq.size).to eq(requests.size)
    expect(client.erase_partner!(**scope)).to include(erased: true, durable: true, count: 4)
    expect(client.contact_pattern(**owner, agent_id: 'one')).to include(sample_count: 0)
    expect(client.contact_pattern(**owner, agent_id: 'two')).to include(sample_count: 1)
    expect(client.contact_pattern(**owner, agent_id: 'one', identity: 'alice:a')).to include(sample_count: 1)
  end

  it 'refuses public, unverifiable and malformed occurrences without writing a row' do
    invalid = [
      { agent_id: nil }, { identity: nil }, { domain_tags: %w[public] }, { origin: :mesh_transfer }, { type: :semantic },
      { occurred_at: -1 }, { receipt_id: 'invalid' }, { receipt_id: 'b' * 64 },
      { content_payload: interaction[:content_payload].except(:generation) },
      { content_payload: interaction[:content_payload].merge(identity: 'bob') },
      { content_payload: interaction[:content_payload].merge(context_key: 'untrusted') },
      { content_payload: interaction[:content_payload].merge(exchange_id: 'other') }
    ]
    invalid.each do |changes|
      expect(client.store_trace(**interaction, **changes)).to include(success: false, stored: false, reason: :invalid_receipt)
    end
    expect(client.store_trace(**correction, content_payload: correction[:content_payload].except(:feedback_id)))
      .to include(success: false, stored: false, reason: :invalid_receipt)
    expect(client.retrieve_by_type(**scope, type: :episodic)).to include(count: 0)
    expect(client.retrieve_by_type(agent_id: 'one', type: :episodic)).to include(count: 0)
  end

  it 'allows a retry after storage is restored without assigning a false receipt' do
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_return(nil)
    expect(client.store_trace(**interaction)).to include(success: false, stored: false, reason: :local_store_unavailable)
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_call_original
    expect(client.store_trace(**interaction)).to include(success: true, replayed: false)
    expect(client.store_trace(**interaction, occurred_at: observed + 1)).to include(success: false, reason: :receipt_conflict)
    expect(client.retrieve_by_type(**scope, type: :episodic)).to include(count: 1)
  end
end
