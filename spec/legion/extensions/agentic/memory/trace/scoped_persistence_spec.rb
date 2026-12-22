# frozen_string_literal: true

require 'tempfile'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Client do
  include_context 'with local memory SQLite'

  let(:client) { described_class.new }
  let(:scope) { { agent_id: 'mind-a', identity: 'Person' } }
  let(:other_person) { scope.merge(identity: 'person') }
  let(:other_agent) { scope.merge(agent_id: 'mind-b') }

  def remember(owner, text: 'concise', tags: nil)
    client.store_trace(**owner, type: :semantic, content_payload: { instruction: text },
                                domain_tags: tags || ["owner:#{owner[:identity]}", 'preference'])
  end

  def connect(owner, first, second)
    3.times { client.hebbian_link(**owner, trace_id_a: first, trace_id_b: second) }
  end

  private :remember, :connect

  it 'requires an explicit matching owner, a stable partition and non-conflicting private tags' do
    expect(remember(scope.except(:identity), tags: ['owner:Person'])).to include(success: false, reason: :identity_required)
    expect(remember(scope, tags: ['owner:person'])).to include(success: false, reason: :scope_mismatch)
    expect(remember(scope, tags: %w[owner:Person partner:person])).to include(success: false, reason: :scope_mismatch)
    expect(remember(scope, tags: ['partner_interaction'])).to include(success: false, reason: :owner_tag_required)
    expect(remember(scope.merge(agent_id: 'default'))).to include(success: false, reason: :invalid_scope)
    expect(remember(scope.merge(identity: '  '))).to include(success: false, reason: :invalid_scope)
    expect(client.erase_partner!(identity: nil)).to include(erased: false)
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(0)
  end

  it 'rejects malformed ownership tags on new and existing rows' do
    malformed = ['owner:Person', { nested: 'owner:other' }]
    expect(remember(scope, tags: malformed)).to include(stored: false, reason: :invalid_tags)
    id = remember(scope).fetch(:trace_id)
    Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: id).update(domain_tags: Legion::JSON.dump(malformed))
    expect(client.trace(**scope, trace_id: id)).to include(found: false)
    expect(client.trace(agent_id: scope[:agent_id], trace_id: id)).to include(found: false)
  end

  it 'rejects placeholder, malformed and oversized agent and owner identifiers before storage' do
    ['anonymous', ' DEFAULT ', 'Unknown', 'x' * 513, "\xff".b, "invalid\0id"].each do |invalid|
      expect(remember(scope.merge(agent_id: invalid))).to include(stored: false, reason: :invalid_scope)
      expect(remember(scope.merge(identity: invalid), tags: ['owner:Person'])).to include(stored: false, reason: :invalid_scope)
    end
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(0)
  end

  it 'accepts a configured non-default agent only when no agent ID was supplied' do
    allow(Legion::Settings).to receive(:[]).and_call_original
    config = Legion::Extensions::Agentic::Memory.default_settings
    config[:agent_id] = 'mind-a'
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
    expect(remember(scope.except(:agent_id))).to include(stored: true, durable: true)
    expect(remember(scope.merge(agent_id: ''))).to include(stored: false)
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).select_map(:partition_id)).to eq(['mind-a'])
  end

  it 'refuses a shared fallback or a foreign injected store and never acknowledges an unavailable database' do
    shared = double('shared')
    expect(shared).not_to receive(:store)
    expect(shared).not_to receive(:write_trace)
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:shared_store)
    expect(described_class.new(store: shared).store_trace(**scope, type: :semantic, domain_tags: ['owner:Person'],
                                                                   content_payload: {})).to include(success: false, reason: :scope_mismatch)
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)

    expect(remember(scope)).to include(stored: false, reason: :local_store_unavailable)
    expect(client.retrieve_by_domain(**scope, domain_tag: 'preference')).to include(success: false, traces: [])
    expect(client.erase_partner!(**scope)).to include(erased: false, durable: false)
  end

  it 'rolls back a failed private write without returning a trace ID or a phantom in-memory entry' do
    db.run("CREATE TRIGGER deny_insert BEFORE INSERT ON memory_traces BEGIN SELECT RAISE(ABORT, 'blocked'); END")
    result = remember(scope)

    expect(result).to include(success: false, reason: :persistence_failed, stored: false)
    expect(result).not_to have_key(:trace_id)
    expect(client.retrieve_by_domain(**scope, domain_tag: 'preference')[:traces]).to be_empty
  end

  it 'keeps private storage errors out of structured exception messages and callers' do
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_return(db)
    allow(db).to receive(:transaction).and_raise(Sequel::DatabaseError, 'private text in database error')
    expect(client).to receive(:handle_exception) do |error, level:, operation:|
      expect(error).to be_a(Legion::Extensions::Agentic::Memory::Trace::StorageError)
      expect(error.message).to include('Sequel::DatabaseError')
      expect(error.message).not_to include('private text')
      expect(error.cause).to be_nil
      expect(error.backtrace).not_to be_empty
      expect(level).to eq(:warn)
      expect(operation).to eq(:memory_trace_storage)
    end
    result = remember(scope)
    expect(result).to include(stored: false, reason: :persistence_failed)
    expect(result.to_s).not_to include('private text')
  end

  it 'reconstructs a bounded framework-only stack when the parser supplies only string frames' do
    store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'mind-a')
    failure = Legion::JSON::ParseError.new('private payload')
    failure.set_backtrace(['/private/path/private-data.rb:42'])
    allow(Legion::JSON).to receive(:load).and_raise(failure)
    expect(store).to receive(:handle_exception) do |error, level:, operation:|
      expect(error.message).not_to include('private payload')
      expect(error.cause).to be_nil
      expect(error.backtrace.size).to be_between(1, 32)
      expect(error.backtrace).to all(match(%r{\Alegion/[a-z0-9_/-]+\.rb:\d+\z}))
      expect(level).to eq(:warn)
      expect(operation).to eq(:memory_trace_content)
    end
    expect(store.send(:parse_db_content, '{broken')).to eq('{broken')
  end

  it 'propagates a programming error from local storage' do
    allow(db).to receive(:transaction).and_raise(NoMethodError, 'broken collaborator')
    expect { remember(scope) }.to raise_error(NoMethodError, 'broken collaborator')
  end

  it 'limits, ranks and reinforces only correctly scoped candidates, once per ID' do
    mine = remember(scope)[:trace_id]
    theirs = remember(other_person)[:trace_id]
    elsewhere = remember(other_agent)[:trace_id]
    public_id = client.store_trace(agent_id: scope[:agent_id], type: :semantic, content_payload: {}, domain_tags: ['preference'])[:trace_id]
    ids = [theirs, mine, mine, elsewhere, public_id]

    expect(client.retrieve_by_domain(**scope, domain_tag: 'preference', limit: 1)[:traces].map { |t| t[:trace_id] }).to eq([mine])
    expect(client.retrieve_by_type(**scope, type: :semantic)[:traces].map { |t| t[:trace_id] }).to eq([mine])
    ranked = client.retrieve_ranked(**scope, trace_ids: ids)
    expect(ranked[:traces].map { |t| t[:trace][:trace_id] }).to eq([mine])
    expect(client.retrieve_and_reinforce(**scope, trace_ids: [])[:count]).to eq(0)
    expect(client.retrieve_and_reinforce(**scope, trace_ids: ids)[:count]).to eq(1)

    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).where(reinforcement_count: 1).select_map(:trace_id)).to eq([mine])
    expect(client.trace(**scope, trace_id: theirs)).to include(found: false)
    expect(client.delete_trace(**scope, trace_id: theirs)).to include(deleted: false)
    expect(client.reinforce(**scope, trace_id: elsewhere)).to include(found: false)
    expect(client.trace(**other_person, trace_id: theirs)).to include(found: true)
  end

  it 'keeps the legacy lookup scoped to the same owner as the keyword interface' do
    id = remember(scope)[:trace_id]
    row = client.trace(agent_id: 'mind-a', identity: 'Person', trace_id: id, extra_context: true)
    expect(row).to include(found: true)
    expect(client.get_trace(agent_id: 'mind-a', identity: 'Person', trace_id: id)).to eq(row)
    expect(client.get_trace(agent_id: 'mind-a', identity: 'person', trace_id: id)).to include(found: false)
  end

  it 'does not expose owned rows to the public store for the same partition' do
    mine = remember(scope)[:trace_id]
    client.store_trace(agent_id: scope[:agent_id], type: :semantic, content_payload: { fact: 'public' })
    public_store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: scope[:agent_id])

    expect(public_store.get(mine)).to be_nil
    expect(public_store.count).to eq(1)
    expect(client.retrieve_ranked(agent_id: scope[:agent_id], trace_ids: [mine])).to include(traces: [])
    expect(client.retrieve_by_domain(domain_tag: 'owner:Person')).to include(success: false, traces: [])
  end

  it 'filters stale links, ancestry and conflicting legacy owner tags before returning data' do
    mine = remember(scope)[:trace_id]
    theirs = remember(other_person)[:trace_id]
    conflict = remember(scope)[:trace_id]
    Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: conflict).update(domain_tags: Legion::JSON.dump(%w[owner:Person partner:person]))
    Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: mine).update(
      associated_traces: Legion::JSON.dump([theirs, conflict]), child_ids: Legion::JSON.dump([theirs]), parent_id: theirs
    )

    expect(client.trace(**scope, trace_id: mine)[:trace]).to include(associated_traces: [], child_trace_ids: [], parent_trace_id: nil)
    expect(client.retrieve_associated(**scope, trace_id: mine)).to include(count: 0)
    expect(client.walk_associations(**scope, start_id: mine)).to include(count: 0)
    expect(client.hebbian_link(**scope, trace_id_a: mine, trace_id_b: theirs)).to include(linked: false)
    expect(client.erase_partner!(**scope)).to include(count: 1)
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).select_map(:trace_id)).to contain_exactly(conflict, theirs)
  end

  it 'erases both kinds of exact owner tags once without touching a different mind, human, or public trace' do
    first = remember(scope, tags: %w[owner:Person partner:Person])[:trace_id]
    second = remember(scope, tags: ['partner:Person'])[:trace_id]
    others = [remember(other_person), remember(other_agent)]
    others << client.store_trace(agent_id: scope[:agent_id], type: :semantic, content_payload: {})
    connect(scope, first, second)
    expect(client.walk_associations(**scope, start_id: first)[:traces].first[:path]).to eq([first, second])
    expect(client.erase_partner!(**scope)).to include(erased: true, durable: true, count: 2)
    expect(client.erase_partner!(**scope)).to include(erased: true, count: 0)
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).select_map(:trace_id)).to match_array(others.map { |entry| entry[:trace_id] })
    expect(Legion::Data::Model::Local::Memory::Association.on(database: db).count).to eq(0)
  end

  it 'does not mistake a silently ignored insert or deletion for durable storage' do
    db.run('CREATE TRIGGER ignore_insert BEFORE INSERT ON memory_traces BEGIN SELECT RAISE(IGNORE); END')
    expect(remember(scope)).to include(stored: false, success: false)
    db.run('DROP TRIGGER ignore_insert')
    expect(remember(scope)).to include(stored: true)

    db.run('CREATE TRIGGER ignore_delete BEFORE DELETE ON memory_traces BEGIN SELECT RAISE(IGNORE); END')
    expect(client.erase_partner!(**scope)).to include(erased: false, success: false)
    expect(client.retrieve_by_type(**scope, type: :semantic)).to include(count: 1)
  end

  it 'does not stop erasing at a retrieval limit or count a doubly tagged trace twice' do
    remember(scope, tags: %w[owner:Person partner:Person])
    row = Legion::Data::Model::Local::Memory::Trace.on(database: db).first
    fields = %i[trace_id partition_id trace_type content domain_tags created_at]
    10_000.times.each_slice(200) do |indices|
      data = indices.map { |index| ["scoped-#{index}", *row.values_at(*fields.drop(1))] }
      Legion::Data::Model::Local::Memory::Trace.on(database: db).import(fields, data)
    end
    remember(other_person)

    expect(client.erase_partner!(**scope)).to include(erased: true, durable: true, count: 10_001)
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(1)
    expect(client.retrieve_by_type(**other_person, type: :semantic)).to include(count: 1)
  end

  it 'keeps type and partition deletes within the authenticated scope' do
    remember(scope)
    remember(other_person)
    remember(other_agent)
    expect(client.erase_by_type(**scope, type: :semantic)).to include(erased: 1)
    expect(client.erase_by_agent(**other_agent, partition_id: scope[:agent_id])).to include(erased: 0)
    expect(client.erase_by_agent(**other_agent, partition_id: other_agent[:agent_id])).to include(erased: 1)
    expect(client.retrieve_by_type(**other_person, type: :semantic)).to include(count: 1)
  end

  it 'keeps tagged private traces out of shared adapters' do
    private_trace = { domain_tags: ['owner:Person'] }
    cache_store = Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore.allocate
    sql_store = Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore.allocate

    expect(sql_store).not_to receive(:db_ready?)
    expect(cache_store.write_trace(trace: private_trace)).to be_nil
    expect(sql_store.write_trace(trace: private_trace)).to be_nil
    expect(cache_store.store(private_trace)).to be_nil
    expect(sql_store.store(private_trace)).to be_nil
  end

  it 'does not acknowledge a failed erasure and leaves links and rows retryable' do
    first = remember(scope)[:trace_id]
    second = remember(scope)[:trace_id]
    connect(scope, first, second)
    db.run("CREATE TRIGGER deny_delete BEFORE DELETE ON memory_traces BEGIN SELECT RAISE(ABORT, 'blocked'); END")

    expect(client.erase_partner!(**scope)).to include(success: false, erased: false, count: 0)
    expect(client.retrieve_associated(**scope, trace_id: first)).to include(count: 1)
    expect(Legion::Data::Model::Local::Memory::Association.on(database: db).count).to eq(2)

    db.run('DROP TRIGGER deny_delete')
    expect(client.erase_partner!(**scope)).to include(erased: true, count: 2)
  end

  context 'with a file-backed connection' do
    around do |example|
      Tempfile.create('memory-partition') do |file|
        @path = file.path
        example.run
      end
    end

    let(:db) { Sequel.sqlite(@path) }

    it 'survives a real close/reopen without losing Unicode, timestamps, evidence or links' do
      now = Time.now.utc
      first = remember(scope, text: 'Résumé – 日本語')[:trace_id]
      second = remember(scope)[:trace_id]
      connect(scope, first, second)
      db.disconnect

      fresh_db = Sequel.sqlite(@path)
      allow(Legion::Data::Local).to receive(:connection).and_return(fresh_db)
      fresh = described_class.new
      row = fresh.trace(**scope, trace_id: first)[:trace]
      expect(row[:content_payload]).to eq(instruction: 'Résumé – 日本語')
      expect(row[:created_at]).to be_within(3).of(now)
      expect(row[:domain_tags]).to eq(%w[owner:Person preference])
      expect(row[:associated_traces]).to eq([second])
      expect(fresh.reinforce(**scope, trace_id: first)).to include(reinforced: true)
      expect(fresh.delete_trace(**scope, trace_id: second)).to include(deleted: true)
      expect(fresh.trace(**scope, trace_id: first)[:trace]).to include(associated_traces: [], reinforcement_count: 1)
    ensure
      fresh_db&.disconnect
    end
  end
end
