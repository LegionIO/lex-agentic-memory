# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Client, 'local dream window' do
  include_context 'with local memory SQLite'

  subject(:client) { described_class.new }

  let(:traces) { Legion::Data::Model::Local::Memory::Trace.on(database: db) }
  let(:records) { Legion::Extensions::Agentic::Memory::Trace }
  let(:conflict) { Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::StaleWindow }
  let(:policy) { { history_limit: 2, recent_limit: 1, association_limit: 2, agenda_page_size: 2 } }
  let(:moment) { Time.utc(2026, 1, 1) }

  around do |example|
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { dream_window: policy } } }) { example.run }
  end

  def add(id:, tags: ['work'], payload: { summary: 'human observation' }, at: moment, **fields)
    content = payload.is_a?(String) ? payload : Legion::JSON.dump(payload)
    traces.insert(trace_id: id, trace_type: 'episodic', partition_id: 'default', content: content, domain_tags: Legion::JSON.dump(tags),
                  created_at: at.iso8601(6), last_reinforced: at.iso8601(6), last_decayed: at.iso8601(6),
                  child_ids: '[]', associated_traces: '[]', **fields)
  end

  def agenda(id:, at:, scope: 'active', **fields)
    payload = { dream_agenda: 'curious', description: 'review' }
    payload[:dream_scope] = scope if scope
    add(id: id, tags: ['dream:curious'], payload: payload, at: at, trace_type: 'semantic', **fields)
  end

  def window
    client.store(window: :dream)
  end

  def ids(store)
    store.all_traces.map { |trace| trace[:trace_id] }
  end

  def checkpoint
    Legion::Data::Model::Local::Memory::MaintenanceCursor.on(database: db).first(partition_id: 'default', kind: 'dream')
  end

  def stage(store)
    trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
      type: :semantic, domain_tags: ['dream:curious'], content_payload: { dream_agenda: 'curious', description: 'new agenda' }
    )
    store.write_trace(trace: trace)
  end

  it 'selects a recent tail and rotates a separate backlog page through restarts without hydrating the shared store' do
    5.times { |index| add(id: "trace-#{index}") }
    expect(records).not_to receive(:shared_store)
    first = window
    expect(ids(first)).to contain_exactly('trace-0', 'trace-1', 'trace-4')
    expect(checkpoint).to be_nil
    first.flush
    expect(checkpoint).to include(last_id: 2, high_water: 5)
    records.reset_store!
    add(id: 'new')
    second = described_class.new.store(window: :dream)
    expect(ids(second)).to contain_exactly('trace-2', 'trace-3', 'new')
    second.flush
    third = window
    expect(ids(third)).to contain_exactly('trace-4', 'new')
    third.flush
    expect(ids(window)).to contain_exactly('trace-0', 'trace-1', 'new')
    expect(records.cached_store).to be_nil
  end

  it 'retains every unreviewed suffix including a short final page and a restart with a smaller prompt' do
    24.times { |index| add(id: "work-#{index}") }
    reviewed = []
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { dream_window: { history_limit: 4 } } } }) do
      24.times do
        reader = described_class.new
        current = reader.store(window: :dream, history_limit: 2)
        ids = current.dream_history_ids
        expect(ids.size).to be_between(1, 2)
        reviewed << ids.first
        current.flush(source_ids: [ids.first], before_trace_id: ids[1])
        saved = checkpoint
        reader.store(window: :dream, resume: true).flush(source_ids: [ids.first], before_trace_id: ids[1])
        expect(checkpoint).to eq(saved)
        records.reset_store!
      end
    end
    expect(reviewed).to eq(Array.new(24) { |index| "work-#{index}" })
    expect(checkpoint).to include(last_id: nil, high_water: nil)
  end

  it 'applies the configured cap and never lets recent or linked records advance the backlog' do
    6.times { |index| add(id: "work-#{index}") }
    [nil, 0, 99].each do |limit|
      current = client.store(window: :dream, history_limit: limit)
      expect(current.dream_history_ids).to eq(%w[work-0 work-1])
      expect { current.flush(before_trace_id: 'work-5') }.to raise_error(conflict)
      expect(checkpoint).to be_nil
    end
    expect { client.store(window: :dream, history_limit: -1) }.to raise_error(ArgumentError, /history_limit/)
    expect(client.store.dream_history_ids).to be_nil
  end

  it 'advances across protected, generated and legacy diagnostic records without erasing the underlying rows' do
    add(id: 'owned', tags: ['partner:someone'])
    add(id: 'logger', tags: %w[error unknown], payload: "RuntimeError: explanation\n src/example.rb:23:in 'go'")
    add(id: 'identity', trace_type: 'identity')
    add(id: 'firmware', trace_type: 'firmware')
    add(id: 'work', unresolved: true)
    agenda(id: 'proposal', at: moment)
    2.times do
      view = window
      expect(ids(view)).to be_empty
      view.flush
    end
    expect(ids(window)).to eq(['work'])
    expect(traces.count).to eq(6)
  end

  it 'loads reachable public neighbors within the configured allowance and stages coactivation until commit' do
    add(id: 'start', associated_traces: Legion::JSON.dump(['neighbor']))
    add(id: 'other')
    add(id: 'neighbor', associated_traces: Legion::JSON.dump(['next']))
    add(id: 'next', associated_traces: Legion::JSON.dump(['beyond']))
    add(id: 'beyond')
    add(id: 'recent')
    view = window
    expect(ids(view)).to contain_exactly('start', 'other', 'recent', 'neighbor', 'next')
    expect(view.associated_traces(trace_id: 'start')).to contain_exactly(include(trace_id: 'neighbor'))
    expect(view.trace(trace_id: 'beyond')).to be_nil
    expect(client.hebbian_link(store: view, trace_id_a: 'other', trace_id_b: 'start')).to include(linked: true)
    expect(checkpoint).to be_nil
    expect(view.pending_changes?).to be(true)
    view.flush(source_ids: %w[start neighbor])
    expect(checkpoint[:last_id]).to eq(2)
    expect(view.pending_changes?).to be(false)
    expect(Legion::Data::Model::Local::Memory::Association.on(database: db).count).to eq(2)
  end

  it 'retains the same object and cursor for an interrupted flush and for a later journal retry' do
    4.times { |i| add(id: "item-#{i}") }
    current = window
    staged = stage(current)
    db.transaction(rollback: :always) { current.flush(source_ids: ['item-1']) }
    expect(checkpoint).to be_nil
    expect(traces.where(trace_id: staged).count).to be_zero
    expect(current.pending_changes?).to be(true)
    expect(client.store(window: :dream, resume: true)).to equal(current)
    current.flush(source_ids: ['item-1'])
    position = checkpoint
    expect(position).to include(last_id: 2, high_water: 4)
    expect(client.store(window: :dream, resume: true)).to equal(current)
    current.flush(source_ids: ['item-1'])
    expect(checkpoint).to eq(position)
    expect(traces.where(trace_id: staged).count).to eq(1)
    expect(window).not_to equal(current)
  end

  context 'when a second SQLite reader reinforces older JSON' do
    let(:source) { traces.where(trace_id: 'source') }
    let(:writer) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'default') }
    let(:write_conflict) { Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict }

    before do
      add(id: 'source', payload: '{ "summary": "review", "count": 1 }', domain_tags: '[ "work" ]')
    end

    it 'retains the original bytes and acknowledges both kinds of reinforcement without invalidating the held evidence' do
      add(id: 'items', payload: '[ "first", "second" ]', domain_tags: nil)
      current = window
      staged = stage(current)
      original = traces.order(:id).select_map(%i[content domain_tags])
      expect(client.retrieve_and_reinforce(store: writer, trace_ids: ['source'])).to include(count: 1)
      expect(client.reinforce(store: writer, trace_id: 'items')).to include(reinforced: true)
      expect(traces.order(:id).select_map(%i[content domain_tags])).to eq(original)
      expect(traces.select_map(:reinforcement_count)).to eq([1, 1])
      expect(current.flush(source_ids: %w[source items])).to be(true)
      expect(traces.where(trace_id: staged).count).to eq(1)
    end

    it 'keeps optimistic checks for concurrent reinforcement and detached record versions' do
      other = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'default')
      old = writer.trace(trace_id: 'source')
      other.write_trace(trace: other.trace(trace_id: 'source').merge(reinforcement_count: 1))
      expect(client.reinforce(store: writer, trace_id: 'source')).to include(reinforced: true)
      expect { writer.write_trace(trace: old.merge(reinforcement_count: 2)) }.to raise_error(write_conflict)
      expect { other.flush }.to raise_error(write_conflict)
      expect(source.get(:reinforcement_count)).to eq(1)
    end

    it 'still checks the exact original text when another writer changed only the encoding' do
      current = window
      writer.write_trace(trace: writer.trace(trace_id: 'source').merge(reinforcement_count: 1))
      source.update(content: Legion::JSON.dump({ summary: 'review', count: 1 }))
      expect { writer.flush }.to raise_error(write_conflict)
      expect { current.flush(source_ids: ['source']) }.to raise_error(conflict)
      expect(source.get(:reinforcement_count)).to eq(0)
    end

    it 'rejects a move into a private scope before either writer can commit' do
      current = window
      writer.write_trace(trace: writer.trace(trace_id: 'source').merge(reinforcement_count: 1))
      source.update(domain_tags: Legion::JSON.dump(['owner:other']))
      expect { writer.flush }.to raise_error(write_conflict)
      expect { current.flush(source_ids: ['source']) }.to raise_error(conflict)
      expect(source.get(:reinforcement_count)).to eq(0)
    end

    { content_payload: { summary: 'review', count: 2 }, domain_tags: %w[work changed] }.each do |field, value|
      it "persists a genuine change to #{field} and invalidates the previous dream" do
        current = window
        staged = stage(current)
        edit = writer.trace(trace_id: 'source').merge(field => value, reinforcement_count: 1)
        writer.write_trace(trace: edit)
        writer.flush
        column = field == :content_payload ? :content : :domain_tags
        expect(source.get(column)).to eq(Legion::JSON.dump(value))
        expect { current.flush(source_ids: ['source']) }.to raise_error(conflict)
        expect(traces.where(trace_id: staged).count).to eq(0)
      end
    end
  end

  it 'rejects stale sources and concurrent readers before installing stale agenda records' do
    add(id: 'source')
    add(id: 'other')
    stale = window
    id = stage(stale)
    traces.where(trace_id: 'source').delete
    expect { stale.flush(source_ids: ['source']) }.to raise_error(conflict)
    expect(traces.where(trace_id: id).count).to be_zero
    expect(checkpoint).to be_nil

    first = window
    delayed = described_class.new.store(window: :dream)
    first.flush
    second = stage(delayed)
    expect { delayed.flush(source_ids: ['other']) }.to raise_error(conflict)
    expect(traces.where(trace_id: second).count).to be_zero
  end

  it 'rejects rewrites to evidence and never migrates an interrupted write to a new scope' do
    add(id: 'selected')
    old = window
    staged = stage(old)
    traces.where(trace_id: 'selected').update(content: 'changed')
    expect { old.flush(source_ids: ['selected']) }.to raise_error(conflict)
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { agent_id: 'other' } } }) do
      expect(client.store(window: :dream, resume: true)).to be_nil
      expect { old.flush }.to raise_error(conflict)
    end
    expect(traces.where(trace_id: staged).count).to be_zero
    expect(checkpoint).to be_nil
  end

  it 'keeps the existing explicit, memory-only and warm full store contracts' do
    loaded = client.store
    expect(loaded.dream_agenda_traces(since: nil)).to be_nil
    expect(window).to equal(loaded)
    explicit = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'elsewhere')
    expect(described_class.new(store: explicit).store(window: :dream)).to equal(explicit)
    records.reset_store!
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    expect(window).to equal(client.store)
  end

  context 'when a scheduled dream requests a bounded page after the shared store has loaded' do
    let(:shared) { client.store }
    let(:page) { client.store(window: :dream, history_limit: 1) }

    before do
      %w[oldest middle newest].each_with_index { |id, index| add(id: id, at: moment + index) }
      shared
    end

    it 'publishes only committed additions and retains the full store and unrelated pending edits' do
      expect(page.dream_history_ids).to eq(['oldest'])
      expect(ids(page)).to contain_exactly('oldest', 'newest')
      id = stage(page)
      shared.write_trace(trace: shared.trace(trace_id: 'middle').merge(reinforcement_count: 8))
      db.transaction(rollback: :always) { page.flush(source_ids: ['oldest']) }
      expect(shared.trace(trace_id: id)).to be_nil
      expect(checkpoint).to be_nil
      page.flush(source_ids: ['oldest'])
      expect(client.store).to equal(shared)
      expect(shared.trace(trace_id: id)).to include(trace_type: :semantic)
      expect(shared.trace(trace_id: 'middle')).to include(reinforcement_count: 8)
      expect(shared.pending_changes?).to be(true)
      expect(traces.where(trace_id: 'middle').get(:reinforcement_count)).not_to eq(8)
      expect(checkpoint).to include(last_id: 1, high_water: 3)
    end

    it 'rejects a quota eviction between selection and commit without publishing an agenda' do
      id = stage(page)
      quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 2)
      result = shared.enforce_trace_limit!(quota: quota, batch_size: 1, scheduled: true)
      expect(result).to include(evicted: 1, within_limits: true)
      expect { page.flush(source_ids: ['oldest']) }.to raise_error(conflict)
      expect(shared.trace(trace_id: id)).to be_nil
      expect(traces.where(trace_id: id).count).to be_zero
      expect(checkpoint).to be_nil
    end

    it 'rejects a document edited by another writer after the dream opened its page' do
      id = stage(page)
      traces.where(trace_id: 'oldest').update(content: 'Revised build instructions.')
      expect { page.flush(source_ids: ['oldest']) }.to raise_error(conflict)
      expect(shared.trace(trace_id: id)).to be_nil
      expect(traces.where(trace_id: id).count).to be_zero
      expect(checkpoint).to be_nil
    end

    it 'does not commit evidence the shared writer is about to remove' do
      id = stage(page)
      shared.delete_trace(trace_id: 'oldest')
      expect { page.flush(source_ids: ['oldest']) }.to raise_error(conflict)
      expect(shared.pending_changes?).to be(true)
      expect(traces.where(trace_id: 'oldest').count).to eq(1)
      expect(traces.where(trace_id: id).count).to be_zero
      expect(checkpoint).to be_nil
    end

    it 'keeps committed coactivation counts visible without double credit on a retry' do
      page.record_coactivation!(trace_id_a: 'oldest', trace_id_b: 'newest')
      expect(shared.associations).to be_empty
      2.times { page.flush(source_ids: %w[oldest newest]) }
      expect(shared.associations.dig('oldest', 'newest')).to eq(1)
      expect(shared.pending_changes?).to be(false)
    end
  end

  it 'streams chronological scoped proposals outside the working page, including microsecond ties, without a database lease across yields' do
    tick = moment + Rational(40, 1_000_000)
    agenda(id: 'new', at: tick + Rational(1, 1_000_000))
    agenda(id: 'a', at: tick)
    agenda(id: 'b', at: tick)
    agenda(id: 'c', at: tick)
    agenda(id: 'other', at: tick, scope: 'different')
    agenda(id: 'other-person', at: tick, partition_id: 'other')
    agenda(id: 'erased', at: tick, storage_tier: 'erased')
    agenda(id: 'legacy', at: moment, scope: nil)
    add(id: 'work')
    view = window
    expect(ids(view)).to eq(['work'])
    feed = view.dream_agenda_traces(since: tick, scopes: ['active'])
    expect(feed.map do |row|
      expect(db.in_transaction?).to be(false)
      row[:trace_id]
    end.force).to eq(%w[a b c new])
    expect(view.dream_agenda_traces(since: nil, newest: true, scopes: ['active']).map { |row| row[:trace_id] }.force).to eq(%w[new c b a])
    selected = view.dream_agenda_traces(since: nil, scopes: ['active', nil])
    expect(selected.map { |row| row[:trace_id] }.force).to eq(%w[legacy a b c new])
    expect(view.dream_agenda_traces(since: nil, scopes: ['missing']).force).to be_empty
  end

  it 'preserves genuine issues and hides only the historical exception envelope from ordinary reads' do
    stack = "Example::Error: bad sample\n source.rb:48:in 'run'"
    add(id: 'issue', tags: %w[error unknown], payload: 'The configuration needs investigation')
    add(id: 'documentation', tags: %w[error docs], payload: stack)
    add(id: 'structured', tags: %w[error unknown], payload: { summary: stack })
    add(id: 'logger', tags: %w[error unknown], payload: stack)
    expect(ids(client.store)).to contain_exactly('issue', 'documentation', 'structured')
    expect(traces.count).to eq(4)
  end

  it 'rejects invalid page and traversal settings before reading a page' do
    [{ history_limit: 0 }, { association_limit: -1 }, { recent_limit: '1' }, { agenda_page_size: 0 }].each do |invalid|
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { dream_window: invalid } } }) do
        expect { window }.to raise_error(ArgumentError, /dream_window/)
      end
    end
  end
end
