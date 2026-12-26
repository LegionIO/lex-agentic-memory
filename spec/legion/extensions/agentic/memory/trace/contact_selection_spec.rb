# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Client, 'contact selection' do
  include_context 'with local memory SQLite'

  subject(:client) { described_class.new }

  let(:scope) { { agent_id: 'installation', identity: 'partner' } }
  let(:query) { scope.merge(domain_tag: 'partner:partner', limit: 1) }
  let(:contact) { { context_key: 'a' * 64, generation: 'b' * 64, events: [event('first')] } }
  let(:tags) { %w[partner_interaction chat partner:partner] }

  def event(exchange)
    Digest::SHA256.hexdigest(Legion::JSON.dump(['input', 'thread', exchange]))
  end

  def attributes(exchange:, **overrides)
    payload = contact.slice(:context_key, :generation).merge(
      identity: scope[:identity], event_id: event(exchange), conversation_id: 'thread', exchange_id: exchange, channel: 'chat'
    )
    { type: :episodic, domain_tags: tags, content_payload: payload.merge(overrides) }
  end

  def save(exchange:, indexed: true, **overrides)
    record = attributes(exchange: exchange, **overrides)
    record[:receipt_id] = event(exchange) if indexed
    client.store_trace(**scope, **record).fetch(:trace_id)
  end

  it 'uses the scoped receipt index before the result limit and preserves ordinary domain reads' do
    original = save(exchange: 'first')
    save(exchange: 'first', generation: 'c' * 64)
    save(exchange: 'first', context_key: 'd' * 64)
    latest = save(exchange: 'different')
    expect(client.retrieve_by_domain(**query)[:traces]).to contain_exactly(include(trace_id: latest))
    result = described_class.new.retrieve_by_domain(**query, contact: contact)
    expect(result).to include(success: true, count: 1)
    expect(result[:traces]).to contain_exactly(include(trace_id: original, reinforcement_count: 0))
  end

  it 'finds historical random IDs alongside indexed contacts without giving replays an extra slot' do
    first = save(exchange: 'first', indexed: false)
    second = save(exchange: 'second')
    4.times { save(exchange: 'second', indexed: false) }
    4.times { |i| save(exchange: "background-#{i}", context_key: 'global') }
    cue = contact.merge(events: [event('first'), event('second')])
    rows = client.retrieve_by_domain(**query, contact: cue, limit: 2)
    expect(rows[:traces].map { |trace| trace[:trace_id] }).to contain_exactly(first, second)
    expect(client.retrieve_by_domain(**query, contact: cue, min_strength: 1.0)[:traces]).to be_empty
  end

  it 'validates indexed rows before a stronger erased receipt can take the only slot' do
    live = save(exchange: 'first')
    erased = save(exchange: 'second')
    rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
    rows.where(trace_id: erased).update(storage_tier: 'erased', strength: 1.0)
    cue = contact.merge(events: [event('first'), event('second')])
    expect(client.retrieve_by_domain(**query, contact: cue)[:traces]).to contain_exactly(include(trace_id: live))
  end

  it 'keeps the first valid historical copy despite earlier and stronger invalid inputs' do
    save(exchange: 'first', indexed: false, conversation_id: 'wrong')
    live = save(exchange: 'first', indexed: false)
    save(exchange: 'first', indexed: false)
    expect(client.retrieve_by_domain(**query, contact: contact)[:traces]).to contain_exactly(include(trace_id: live))
  end

  it 'does not use dream summaries, transferred reports or a mismatched input digest' do
    entry = attributes(exchange: 'first')
    client.store_trace(**scope, **entry, type: :semantic)
    client.store_trace(**scope, **entry, origin: :mesh_transfer)
    client.store_trace(**scope, **entry, domain_tags: %w[dream:reflection partner:partner])
    save(exchange: 'first', indexed: false, conversation_id: 'different')
    expect(client.retrieve_by_domain(**query, contact: contact)).to include(success: true, count: 0, traces: [])
  end

  it 'never broadens an empty, invalid or unowned selector' do
    save(exchange: 'first')
    expect(client.retrieve_by_domain(**query, contact: contact.merge(events: []))).to include(success: true, count: 0)
    [nil, 'other'].each do |owner|
      expect(client.retrieve_by_domain(**query, identity: owner, contact: contact)).to include(success: false, count: 0)
    end
    expect(client.retrieve_by_domain(**query, agent_id: 'other', contact: contact)[:traces]).to be_empty
    [false, {}, contact.merge(generation: 'stale'), contact.merge(context_key: ''), contact.merge(events: [nil])].each do |bad|
      expect(client.retrieve_by_domain(**query, contact: bad)).to include(success: false, reason: :invalid_contact, count: 0)
    end
  end

  it 'applies the configured sample bound without truncating requested event IDs' do
    cue = contact.merge(events: [event('first'), event('second')])
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { trace_query: { contact_sample_limit: 1 } } } }) do
      expect(client.retrieve_by_domain(**query, contact: cue)).to include(success: false, reason: :invalid_contact)
    end
  end

  it 'uses the same allowed contact count for reads and selection independently of the write batch size' do
    options = { trace: { local_batch_size: 1 }, trace_query: { contact_sample_limit: 400 } }
    sample = contact.merge(events: Array.new(400) { |index| event(index.to_s) })
    receipt = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceReceipt
    Legion::Settings.with_overlay(extensions: { agentic: { memory: options } }) do
      expect(client.contact_pattern(**scope, **contact.slice(:context_key, :generation))).to include(success: true)
      expect(receipt.valid_contact?(**query, contact: sample)).to be(true)
      expect(receipt.valid_contact?(**query, contact: sample.merge(events: sample[:events] + [event('extra')]))).to be(false)
    end
  end

  it 'checks the same scope on an injected store and keeps private clients on SQLite' do
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_return(nil)
    store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: scope[:agent_id], identity: scope[:identity])
    trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace
    store.write_trace(trace: trace.new_trace(**attributes(exchange: 'first', context_key: 'global'), partition_id: scope[:agent_id]))
    record = trace.new_trace(**attributes(exchange: 'first'), partition_id: scope[:agent_id])
    store.write_trace(trace: record)
    expect(store.retrieve_by_domain(query[:domain_tag], limit: 1, contact: contact)).to contain_exactly(include(trace_id: record[:trace_id]))
    expect(described_class.new(store: store).retrieve_by_domain(**query, contact: contact)).to include(success: false, reason: :local_store_unavailable)
  end

  it 'never falls back to an unscoped public cache or SQL adapter' do
    [Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore,
     Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore].each do |adapter|
      expect(adapter.allocate.traces_by_domain(domain_tag: query[:domain_tag], contact: contact)).to eq([])
    end
  end
end
