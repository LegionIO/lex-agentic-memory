# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Runners::Traces do
  before(:each) { Legion::Extensions::Agentic::Memory::Trace.reset_store! }

  let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new }

  describe '#store_trace' do
    it 'stores a semantic trace and returns id' do
      result = client.store_trace(type: :semantic, content_payload: { fact: 'test' })
      expect(result[:trace_id]).to match(/\A[0-9a-f-]{36}\z/)
      expect(result[:trace_type]).to eq(:semantic)
      expect(result[:strength]).to eq(0.5)
    end

    it 'stores all 7 trace types' do
      Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace::TRACE_TYPES.each do |type|
        result = client.store_trace(type: type, content_payload: {})
        expect(result[:trace_type]).to eq(type)
      end
    end
  end

  describe '#get_trace' do
    it 'retrieves a stored trace' do
      stored = client.store_trace(type: :episodic, content_payload: { event: 'meeting' })
      result = client.get_trace(trace_id: stored[:trace_id])
      expect(result[:found]).to be true
      expect(result[:trace][:content_payload]).to eq({ event: 'meeting' })
    end

    it 'returns found: false for missing traces' do
      result = client.get_trace(trace_id: 'nonexistent')
      expect(result[:found]).to be false
    end
  end

  describe '#retrieve_by_type' do
    it 'returns traces of specified type' do
      client.store_trace(type: :semantic, content_payload: { fact: 'a' })
      client.store_trace(type: :semantic, content_payload: { fact: 'b' })
      client.store_trace(type: :episodic, content_payload: { event: 'c' })

      result = client.retrieve_by_type(type: :semantic)
      expect(result[:count]).to eq(2)
    end
  end

  describe '#retrieve_by_domain' do
    it 'returns traces matching domain tag' do
      client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['work'])
      client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['personal'])

      result = client.retrieve_by_domain(domain_tag: 'work')
      expect(result[:count]).to eq(1)
    end
  end

  describe 'scoped retrieval' do
    include_context 'with local memory SQLite'

    let(:agent) { 'scoped-agent' }
    let(:reader) { { agent_id: agent, identity: 'alice' } }
    let(:other) { { agent_id: agent, identity: 'bob' } }
    let(:alice) do
      client.store_trace(**reader, type: :semantic, content_payload: { fact: 'alice work' }, domain_tags: ['work', 'partner:alice'])
    end
    let(:bob) do
      client.store_trace(**other, type: :identity, content_payload: { fact: 'bob work' }, domain_tags: ['work', 'owner:bob'])
    end
    let(:unrelated) do
      client.store_trace(**reader, type: :identity, content_payload: { fact: 'alice home' }, domain_tags: ['home', 'partner:alice'])
    end
    let(:ids) { [alice, bob, unrelated].map { |trace| trace.fetch(:trace_id) } }

    it 'applies configured limits after filtering the current owner and honors an explicit unbounded private domain query' do
      query = Legion::Extensions::Agentic::Memory.default_settings[:trace_query].merge(type_limit: 1, domain_limit: 1, association_limit: 1, max_hops: 1,
                                                                                       min_strength: 0.4, reinforcement_limit: 1)
      allow(Legion::Settings).to receive(:[]).and_call_original
      config = Legion::Extensions::Agentic::Memory.default_settings
      config[:trace_query] = query
      config[:trace][:coactivation_threshold] = 1
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
      primary = alice.fetch(:trace_id)
      stronger = client.store_trace(**reader, type: :semantic, content_payload: {}, domain_tags: ['work', 'owner:alice']).fetch(:trace_id)
      Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: stronger).update(strength: 0.8)
      foreign = bob.fetch(:trace_id)
      home = unrelated.fetch(:trace_id)
      [stronger, home].each { |id| client.hebbian_link(**reader, trace_id_a: primary, trace_id_b: id) }
      expect(client.retrieve_by_type(**reader, type: :semantic)[:traces]).to contain_exactly(include(trace_id: stronger))
      expect(client.retrieve_by_domain(**reader, domain_tag: 'work')[:traces]).to contain_exactly(include(trace_id: stronger))
      expect(client.retrieve_by_domain(**reader, domain_tag: 'work', limit: nil)[:count]).to eq(2)
      expect(client.retrieve_associated(**reader, trace_id: primary)[:count]).to eq(1)
      expect(client.retrieve_associated(**reader, trace_id: primary, limit: 2)[:count]).to eq(2)
      expect(client.walk_associations(**reader, start_id: stronger)[:count]).to eq(1)
      expect(client.walk_associations(**reader, start_id: stronger, max_hops: 2)[:count]).to eq(2)

      expect(client.retrieve_and_reinforce(**reader, domain_tag: 'work')[:traces]).to contain_exactly(include(trace_id: stronger))
      query[:min_strength] = 0.7
      expect(client.retrieve_and_reinforce(**reader, trace_ids: [primary, foreign], limit: 2)[:count]).to eq(0)
      expect(client.retrieve_and_reinforce(**reader, domain_tag: 'work', limit: 2)[:count]).to eq(1)
      expect(client.retrieve_ranked(**reader, trace_ids: [primary])[:traces].size).to eq(1)
      expect(client.walk_associations(**reader, start_id: stronger)[:count]).to eq(0)
      query[:min_strength] = 0.5
      expect(client.retrieve_and_reinforce(**reader, domain_tag: 'work', limit: 2)[:count]).to eq(2)
      expect(client.trace(**other, trace_id: foreign)[:trace][:reinforcement_count]).to eq(0)
    end

    it 'filters ranked candidates by principal and domain without reinforcing them' do
      before = client.get_trace(**reader, trace_id: alice[:trace_id])[:trace].dup

      result = client.retrieve_ranked(trace_ids: ids, **reader, domain_tag: 'work')

      expect(result[:traces].map { |entry| entry[:trace][:trace_id] }).to eq([alice[:trace_id]])
      expect(result[:traces].first[:score]).to be > 0
      expect(client.get_trace(**reader, trace_id: alice[:trace_id])[:trace]).to eq(before)
    end

    it 'does not return private or conflicting-owner traces to an anonymous or different principal' do
      shared = client.store_trace(agent_id: agent, type: :semantic, content_payload: { fact: 'public' }, domain_tags: ['work'])
      mixed = client.store_trace(**reader, type: :semantic, content_payload: {},
                                           domain_tags: ['work', 'partner:alice', 'owner:bob'])
      expect(mixed).to include(success: false, reason: :scope_mismatch)
      # A conflicting row may predate the validation on new writes.
      conflict = client.store_trace(**reader, type: :semantic, content_payload: {}, domain_tags: ['partner:alice'])
      tags = Legion::JSON.dump(%w[work partner:alice owner:bob])
      Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: conflict.fetch(:trace_id)).update(domain_tags: tags)
      candidates = ids + [shared.fetch(:trace_id), conflict.fetch(:trace_id)]

      anonymous = client.retrieve_ranked(agent_id: agent, trace_ids: candidates, identity: nil)
      scoped = client.retrieve_ranked(trace_ids: candidates, **reader, domain_tag: 'work')

      expect(anonymous[:traces].map { |entry| entry[:trace][:trace_id] }).to eq([shared[:trace_id]])
      expect(scoped[:traces].map { |entry| entry[:trace][:trace_id] }).to eq([alice[:trace_id]])
    end

    it 'keeps unscoped explicit candidate ranking available to standalone callers' do
      public_ids = %i[semantic episodic identity].map do |type|
        client.store_trace(type: type, content_payload: {}).fetch(:trace_id)
      end
      result = client.retrieve_ranked(trace_ids: public_ids + ids)

      expect(result[:traces].map { |entry| entry[:trace][:trace_id] }).to contain_exactly(*public_ids)
      expect(client.retrieve_ranked(agent_id: agent, trace_ids: ids)[:traces]).to be_empty
      expect(client.retrieve_ranked[:traces]).to eq([])
    end

    it 'reinforces only authorized relevant candidates before applying the limit' do
      result = client.retrieve_and_reinforce(trace_ids: ids + [alice[:trace_id]], **reader, domain_tag: 'work', limit: 1)

      expect(result[:traces].map { |trace| trace[:trace_id] }).to eq([alice[:trace_id]])
      expect(client.get_trace(**reader, trace_id: alice[:trace_id])[:trace][:reinforcement_count]).to eq(1)
      expect(client.get_trace(**other, trace_id: bob[:trace_id])[:trace][:reinforcement_count]).to eq(0)
      expect(client.get_trace(**reader, trace_id: unrelated[:trace_id])[:trace][:reinforcement_count]).to eq(0)
    end

    it 'does not fall back to global traces when an explicit candidate list is empty' do
      alice

      expect(client.retrieve_and_reinforce(trace_ids: [])).to eq(count: 0, traces: [])
      expect(client.retrieve_and_reinforce(**reader, trace_ids: [])).to include(count: 0, traces: [], success: true)
      expect(client.get_trace(**reader, trace_id: alice[:trace_id])[:trace][:reinforcement_count]).to eq(0)
    end

    it 'selects domain candidates from the store when no ids are supplied' do
      ids

      result = client.retrieve_and_reinforce(**reader, domain_tag: 'work', limit: 1)

      expect(result[:traces].map { |trace| trace[:trace_id] }).to eq([alice[:trace_id]])
      expect(client.get_trace(**other, trace_id: bob[:trace_id])[:trace][:reinforcement_count]).to eq(0)
    end
  end

  describe '#delete_trace' do
    it 'removes a trace' do
      stored = client.store_trace(type: :semantic, content_payload: {})
      client.delete_trace(trace_id: stored[:trace_id])
      result = client.get_trace(trace_id: stored[:trace_id])
      expect(result[:found]).to be false
    end
  end

  describe '#erase_partner!' do
    include_context 'with local memory SQLite'

    let(:agent_id) { 'test-agent' }

    it 'erases all partner-tagged traces for the given identity' do
      3.times { client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['partner:alice'], identity: 'alice', agent_id: agent_id) }
      2.times { client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['partner:bob'], identity: 'bob', agent_id: agent_id) }

      result = client.erase_partner!(identity: 'alice', agent_id: agent_id)

      expect(result[:erased]).to be true
      expect(result[:identity]).to eq('alice')
      expect(result[:count]).to eq(3)

      expect(client.retrieve_by_domain(domain_tag: 'partner:alice', identity: 'alice', agent_id: agent_id)[:count]).to eq(0)
      expect(client.retrieve_by_domain(domain_tag: 'partner:bob', identity: 'bob', agent_id: agent_id)[:count]).to eq(2)
    end

    it 'erases owner-tagged traces for the given identity' do
      2.times { client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['owner:alice'], identity: 'alice', agent_id: agent_id) }
      client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['partner:alice'], identity: 'alice', agent_id: agent_id)

      result = client.erase_partner!(identity: 'alice', agent_id: agent_id)

      expect(result[:count]).to eq(3)
      expect(client.retrieve_by_domain(domain_tag: 'owner:alice', identity: 'alice', agent_id: agent_id)[:count]).to eq(0)
      expect(client.retrieve_by_domain(domain_tag: 'partner:alice', identity: 'alice', agent_id: agent_id)[:count]).to eq(0)
    end

    it 'returns count: 0 when no traces exist for the identity' do
      result = client.erase_partner!(identity: 'ghost', agent_id: agent_id)

      expect(result[:erased]).to be true
      expect(result[:identity]).to eq('ghost')
      expect(result[:count]).to eq(0)
    end

    it 'does not erase traces belonging to other identities' do
      client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['partner:alice'], identity: 'alice', agent_id: agent_id)
      client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['partner:bob'], identity: 'bob', agent_id: agent_id)
      client.store_trace(type: :semantic, content_payload: {}, domain_tags: ['owner:carol'], identity: 'carol', agent_id: agent_id)

      client.erase_partner!(identity: 'alice', agent_id: agent_id)

      expect(client.retrieve_by_domain(domain_tag: 'partner:bob', identity: 'bob', agent_id: agent_id)[:count]).to eq(1)
      expect(client.retrieve_by_domain(domain_tag: 'owner:carol', identity: 'carol', agent_id: agent_id)[:count]).to eq(1)
    end
  end
end
