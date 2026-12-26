# frozen_string_literal: true

require 'digest/sha2'
require 'tempfile'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Client, '#contact_pattern' do
  include_context 'with local memory SQLite'

  let(:client) { described_class.new }
  let(:scope) { { agent_id: 'installation-one', identity: 'person-one', context_key: 'global', generation: digest(%w[relationship one]) } }
  let(:started) { Time.utc(2026, 1, 1) }
  let(:empty) { { success: true, sample_count: 0, last_contact_at: nil, last_event_id: nil, contact_id: nil, intervals: [] } }

  def digest(values)
    Digest::SHA256.hexdigest(Legion::JSON.dump(values))
  end

  def contact(at:, exchange:, owner: scope, payload: {}, tags: nil, type: :episodic, origin: :direct_experience, **)
    allow(Time).to receive(:now).and_return(started + at)
    event = digest(['input', 'conversation', exchange])
    fields = owner.slice(:identity, :generation, :context_key).merge(
      event_id: event, conversation_id: 'conversation', exchange_id: exchange, channel: 'chat'
    )
    tags ||= ['partner_interaction', 'chat', "partner:#{owner[:identity]}"]
    result = client.store_trace(**owner.slice(:agent_id, :identity), type: type, origin: origin,
                                                                     content_payload: fields.merge(payload), domain_tags: tags)
    expect(result).to include(success: true, durable: true)
    result.fetch(:trace_id)
  end

  it 'uses the first accepted time of each distinct event and returns no trace or conversation content' do
    contact(at: 0, exchange: 'first', payload: { statement: 'must remain private' })
    contact(at: 5, exchange: 'second')
    contact(at: 16, exchange: 'third')
    contact(at: 99, exchange: 'first')
    event = digest(%w[input conversation third])
    expect(client.contact_pattern(**scope)).to eq(
      success: true, sample_count: 3, intervals: [5.0, 11.0], last_contact_at: started + 16,
      last_event_id: event, contact_id: digest([scope[:agent_id], scope[:identity], scope[:context_key], scope[:generation], event])
    )
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(4)
  end

  it 'applies each scope before the live sample limit and binds the same input to distinct contacts' do
    4.times { |i| contact(at: i, exchange: "turn-#{i}") }
    peers = [scope.merge(identity: 'Person-one'), scope.merge(agent_id: 'installation-two'),
             scope.merge(generation: digest(['replacement'])), scope.merge(context_key: digest(%w[project workspace]))]
    peers.each_with_index { |owner, i| contact(at: 30 + i, exchange: 'turn-3', owner: owner) }
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { trace_query: { contact_sample_limit: 2 } } } }) do
      expect(client.contact_pattern(**scope)).to include(sample_count: 2, intervals: [1.0], last_contact_at: started + 3)
      ids = peers.map { |owner| client.contact_pattern(**owner) }
      expect(ids).to all(include(sample_count: 1, intervals: []))
      expect((ids + [client.contact_pattern(**scope)]).map { |row| row[:contact_id] }.uniq.size).to eq(5)
    end
    expect(client.contact_pattern(**scope)).to include(sample_count: 4, intervals: [1.0, 1.0, 1.0])
  end

  it 'skips mismatched digests before choosing the original and spending a single result slot' do
    contact(at: 1, exchange: 'first', payload: { conversation_id: 'not-the-input' })
    contact(at: 2, exchange: 'first')
    contact(at: 3, exchange: 'first')
    contact(at: 4, exchange: 'second', payload: { event_id: 'a' * 64 })
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { trace_query: { contact_sample_limit: 1 } } } }) do
      expect(client.contact_pattern(**scope)).to include(sample_count: 1, last_contact_at: started + 2)
    end
  end

  it 'ignores imports, unrelated rows, unbound legacy activity, conflicting owners and fabricated event identifiers' do
    contact(at: 1, exchange: 'mesh', origin: :mesh_transfer)
    contact(at: 2, exchange: 'import', type: :semantic)
    contact(at: 3, exchange: 'wrong-tag', tags: ['preference', "partner:#{scope[:identity]}"])
    contact(at: 4, exchange: 'missing-generation', payload: { generation: nil })
    contact(at: 5, exchange: 'wrong-owner', payload: { identity: 'other-person' })
    contact(at: 6, exchange: 'forged', payload: { event_id: digest(['something-else']) })
    contact(at: 7, exchange: 'legacy', payload: { event_id: nil })
    mixed = contact(at: 8, exchange: 'conflict')
    invalid = contact(at: 9, exchange: 'malformed')
    rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
    rows.where(trace_id: mixed).update(domain_tags: Legion::JSON.dump(%w[partner_interaction partner:person-one owner:other-person]))
    rows.where(trace_id: invalid).update(content: 'unstructured')
    expect(client.contact_pattern(**scope)).to eq(empty)
  end

  it 'rejects invalid and mismatched scopes before reading from a store' do
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:shared_store)
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:local_database)
    [scope.merge(identity: nil), scope.merge(identity: 'anonymous'), scope.merge(identity: 1), scope.merge(agent_id: nil), scope.merge(agent_id: 'default'),
     scope.merge(context_key: 'project'), scope.merge(context_key: nil), scope.merge(generation: ''), scope.merge(generation: 'A' * 64)].each do |invalid|
      expect(client.contact_pattern(**invalid)).to eq(success: false, reason: :invalid_scope)
    end
    injected = described_class.new(store: double('shared store'))
    expect(injected.contact_pattern(**scope)).to eq(success: false, reason: :scope_mismatch)
  end

  it 'rejects an invalid sample bound before reading a database' do
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:local_database)
    [nil, 0, -1, 1.5, 401].each do |limit|
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { trace_query: { contact_sample_limit: limit } } } }) do
        expect { client.contact_pattern(**scope) }.to raise_error(ArgumentError, /contact_sample_limit/)
      end
    end
  end

  it 'reports a failed projection without exposing the private query or falling back to shared storage' do
    failure = Sequel::DatabaseError.new('private query text')
    allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope).to receive(:new).and_wrap_original do |method, **fields|
      method.call(**fields).tap { |view| allow(view).to receive(:rows).and_raise(failure) }
    end
    expect(client).to receive(:handle_exception) do |error, level:, operation:|
      expect(error).to be_a(Legion::Extensions::Agentic::Memory::Trace::StorageError)
      expect(error.message).not_to include('private query text')
      expect(level).to eq(:warn)
      expect(operation).to eq(:memory_contact_pattern)
    end
    expect(client.contact_pattern(**scope)).to eq(success: false, reason: :persistence_failed)
  end

  it 'does not turn loss of local storage into an empty personal baseline or a shared lookup' do
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:shared_store)
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    expect(client.contact_pattern(**scope)).to eq(success: false, reason: :local_store_unavailable)
  end

  it 'does not expose the projection through any Memory runner' do
    expect(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces).not_to respond_to(:contact_pattern)
    expect(Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation).not_to respond_to(:contact_pattern)
  end

  context 'when a file-backed store is reopened' do
    around do |example|
      Tempfile.create('contact-pattern') do |file|
        @path = file.path
        example.run
      end
    end

    let(:db) { Sequel.sqlite(@path) }

    it 'rebuilds from retained events and honors deletion and partner erasure across projects and restart' do
      foreign = scope.merge(identity: 'person-two')
      project = scope.merge(context_key: digest(%w[project one]))
      contact(at: 0, exchange: 'one')
      latest = contact(at: 10, exchange: 'two')
      contact(at: 20, exchange: 'three', owner: project)
      contact(at: 30, exchange: 'four', owner: foreign)
      db.disconnect
      reopened = Sequel.sqlite(@path)
      allow(Legion::Data::Local).to receive(:connection).and_return(reopened)
      fresh = described_class.new
      expect(fresh.contact_pattern(**scope)).to include(sample_count: 2, last_contact_at: started + 10)
      expect(fresh.delete_trace(**scope.slice(:agent_id, :identity), trace_id: latest)).to include(deleted: true)
      expect(client.contact_pattern(**scope)).to include(sample_count: 1, last_contact_at: started)
      expect(fresh.erase_partner!(**scope.slice(:agent_id, :identity))).to include(success: true, durable: true, count: 2)
      expect(client.contact_pattern(**scope)).to eq(empty)
      expect(client.contact_pattern(**project)).to eq(empty)
      expect(client.contact_pattern(**foreign)).to include(sample_count: 1, last_contact_at: started + 30)
    ensure
      reopened&.disconnect
    end
  end
end
