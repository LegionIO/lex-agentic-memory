# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::Store, 'concurrent local views' do
  include_context 'with local memory SQLite'

  let(:store) { described_class.new }
  let(:rows_for_store) { Legion::Data::Model::Local::Memory::Trace.on(database: db) }
  let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store) }
  let(:trace_module) { Legion::Extensions::Agentic::Memory::Trace }
  let(:helper) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }
  let(:conflict) { Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict }

  def add_trace(text:)
    store.write_trace(trace: helper.new_trace(type: :semantic, content_payload: { text: text }))
  end

  private :add_trace

  describe 'bounded index traversal' do
    let(:index_class) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store::Index }
    let(:items) { %w[first second third fourth fifth].to_h { |id| [id, Object.new.freeze] } }
    let(:index) { index_class.new(entries: items, page_size: 2).freeze }

    it 'accepts extensible keyword lookups without changing Ruby index operators' do
      expect(index.key?(id: 'first', context: :test)).to be(true)
      expect(index.fetch(id: 'first', context: :test)).to equal(index['first'])
      expect { index.fetch(id: 'absent') }.to raise_error(KeyError)
      expect(index.keys(context: :test)).to eq(items.keys)
      expect(index.values(context: :test)).to eq(items.values)
      expect(index.to_h(context: :test)).to eq(items)
      pairs = {}
      index.each(context: :test) { |id, record| pairs[id] = record }
      expect(pairs).to eq(items)
    end

    it 'returns the original records and charges deleted slots without extending an active cycle' do
      first, cursor, examined = index.maintenance_page(cursor: nil, limit: 1)
      expect(first.first).to equal(items['first'])
      expect(examined).to eq(1)
      expect(cursor).to be_frozen
      changed = index.dup
      %w[first second third].each { |id| changed.remove!(id: id) }
      changed['second'] = Object.new.freeze
      changed['sixth'] = Object.new.freeze
      changed.freeze

      records, following, count = changed.maintenance_page(cursor: cursor, limit: 2)
      expect([records, count]).to eq([[], 2])
      expect(following).not_to be_nil
      last, finished, count = changed.maintenance_page(cursor: following, limit: 3)
      expect(last).to eq(items.values_at('fourth', 'fifth'))
      expect([finished, count]).to eq([nil, 2])
      expect(changed.maintenance_page(cursor: nil, limit: 7).first).to eq(changed.values)
      expect(index.maintenance_page(cursor: cursor, limit: 2).first).to eq(items.values_at('second', 'third'))
    end

    it 'uses current values on later pages and starts over on a replacement view' do
      _, cursor, = index.maintenance_page(cursor: nil, limit: 2)
      value = Object.new.freeze
      changed = index.updated(entries: { 'third' => value }).freeze
      expect(changed.maintenance_page(cursor: cursor, limit: 1).first).to eq([value])
      replacement = index_class.new(entries: { 'new' => value }, page_size: 1).freeze
      expect(replacement.maintenance_page(cursor: cursor, limit: 1)).to eq([[value], nil, 1])
      expect(index_class.new(entries: {}, page_size: 1).maintenance_page(cursor: nil, limit: 1)).to eq([[], nil, 0])
      expect { index.maintenance_page(cursor: nil, limit: 0) }.to raise_error(ArgumentError)
    end
  end

  it 'isolates nested input, detached point reads, snapshots and association lookups' do
    trace = helper.new_trace(type: :semantic, content_payload: { parts: [+'original'] }, domain_tags: [+'one'])
    id = store.write_trace(trace: trace)
    snapshot = store.all_traces
    trace[:content_payload][:parts].first.replace('input edit')
    trace[:domain_tags].clear
    copy = store.trace(trace_id: id)
    copy[:domain_tags].first.replace('read edit')
    expect(store.trace(trace_id: id)).to include(content_payload: { parts: ['original'] }, domain_tags: ['one'])
    expect(store.associations['unknown']).to be_nil
    expect(store.associations).to be_empty
    expect { snapshot.first[:domain_tags] << 'mutation' }.to raise_error(FrozenError)
    expect(Legion::JSON.load(Legion::JSON.dump(copy)).keys).to match_array(trace.keys)
    store.write_trace(trace: copy)
    expect(store.trace(trace_id: id)[:domain_tags]).to eq(['read edit'])
    expect(snapshot.first[:domain_tags]).to eq(['one'])
  end

  it 'keeps order and snapshots stable across page boundaries, edits and removals' do
    settings = { agentic: { memory: { trace: { local_batch_size: 2 } } } }
    Legion::Settings.with_overlay(extensions: settings) do
      ids = Array.new(7) { |index| add_trace(text: index.to_s) }
      store.flush
      original = store.all_traces
      store.delete_many(trace_ids: ids.values_at(0, 3, 6))
      store.write_trace(trace: store.trace(trace_id: ids[4]).merge(confidence: 0.84))
      extra = Array.new(3) { add_trace(text: 'next') }
      store.flush
      expected = ids.values_at(1, 2, 4, 5) + extra
      expect(store.all_traces.map { |row| row[:trace_id] }).to eq(expected)
      expect(store.count).to eq(expected.size)
      expect(described_class.new.traces.keys).to match_array(expected)
      expect(original.map { |row| row[:trace_id] }).to eq(ids)
      expect(original[4][:confidence]).not_to eq(0.84)
    end
  end

  it 'allows reads, edits and deletion from a maintenance callback and skips stale candidates' do
    first = add_trace(text: 'one')
    second = add_trace(text: 'two')
    store.flush
    batch = store.all_traces
    calls = 0
    result = store.maintain_batch(traces: batch) do |row|
      calls += 1
      fresh = store.trace(trace_id: row[:trace_id])
      if row[:trace_id] == first
        store.write_trace(trace: fresh.merge(confidence: 0.81))
      else
        store.delete_trace(trace_id: second)
      end
      :prune
    end
    expect(result).to eq(updated: 0, removed: 0)
    expect(calls).to eq(2)
    expect(store.pending_changes?).to be(true)
    expect(store.flush).to be(true)
    reopened = described_class.new
    expect(reopened.trace(trace_id: first)).to include(confidence: 0.81)
    expect(reopened.trace(trace_id: second)).to be_nil
  end

  it 'rolls back a decay write when a newer edit arrives during SQLite persistence' do
    id = add_trace(text: 'old')
    store.flush
    prior = store.trace(trace_id: id)
    allow(store).to receive(:write_maintenance!).and_wrap_original do |method, **args|
      method.call(**args)
      expect(store.count).to eq(1)
      store.write_trace(trace: store.trace(trace_id: id).merge(strength: 0.92))
    end
    expect(client.decay_cycle(tick_count: 10)).to include(decayed: 0, pruned: 0)
    expect(described_class.new.trace(trace_id: id)[:strength]).to eq(prior[:strength])
    expect(store.flush).to be(true)
    expect(described_class.new.trace(trace_id: id)).to include(strength: 0.92)
  end

  it 'does not probe both schemas again for each batch on a verified connection' do
    3.times { add_trace(text: 'live') }
    store.flush
    expect(trace_module).not_to receive(:local_database)
    store.all_traces.each do |trace|
      result = store.maintain_batch(traces: [trace]) { { storage_tier: :cold } }
      expect(result).to eq(updated: 1, removed: 0)
    end
  end

  it 'merges an edit made after decay commits but before its result is published' do
    id = add_trace(text: 'overlap')
    store.flush
    allow(store).to receive(:apply_maintenance!).and_wrap_original do |method, **args|
      live = store.trace(trace_id: id)
      expect(live[:strength]).to eq(0.5)
      expect(rows_for_store.where(trace_id: id).get(:strength)).to be < live[:strength]
      store.write_trace(trace: live.merge(strength: 0.8, confidence: 0.91, last_reinforced: Time.now.utc))
      method.call(**args)
    end
    expect(client.decay_cycle(tick_count: 10)).to include(decayed: 1)
    expect(store.pending_changes?).to be(true)
    expect(store.flush).to be(true)
    expect(described_class.new.trace(trace_id: id)).to include(strength: 0.8, confidence: 0.91)
  end

  it 'does not revive a committed prune during publication or hide a concurrent unrelated edit' do
    id = add_trace(text: 'expired')
    store.flush
    stale = store.trace(trace_id: id)
    added = nil
    allow(store).to receive(:apply_maintenance!).and_wrap_original do |method, **args|
      expect(rows_for_store.where(trace_id: id)).to be_empty
      expect { store.write_trace(trace: stale.merge(unresolved: true)) }.to raise_error(conflict)
      added = add_trace(text: 'arrived')
      method.call(**args)
    end
    expect(store.maintain_batch(traces: store.all_traces) { :prune }).to eq(updated: 0, removed: 1)
    expect(store.flush).to be(true)
    expect(described_class.new.traces.keys).to eq([added])
  end

  it 'acknowledges a public reinforcement once between a maintenance commit and publication' do
    id = add_trace(text: 'reinforce')
    store.flush
    result = nil
    allow(store).to receive(:apply_maintenance!).and_wrap_original do |method, **args|
      result = client.reinforce(trace_id: id)
      expect(store.pending_changes?).to be(false)
      expect(described_class.new.trace(trace_id: id)).to include(reinforcement_count: 1, strength: result[:new_strength])
      method.call(**args)
    end

    expect(client.decay_cycle(tick_count: 10)).to include(decayed: 1, pruned: 0)
    expect(result).to include(found: true, reinforced: true)
    expect(store.pending_changes?).to be(false)
    expect(store.flush).to be(true)
    expected = { strength: result.fetch(:new_strength), reinforcement_count: 1 }
    expect(store.trace(trace_id: id)).to include(expected)
    expect(described_class.new.trace(trace_id: id)).to include(expected)
  end

  it 'returns the current version from retrieval and reinforcement' do
    id = add_trace(text: 'one')
    store.flush
    updated = client.retrieve_and_reinforce(trace_ids: [id]).fetch(:traces).first
    expect(updated[:reinforcement_count]).to eq(1)
    expect(store.write_trace(trace: updated.merge(confidence: 0.7))).to eq(id)
    store.flush
    expect(described_class.new.trace(trace_id: id)).to include(confidence: 0.7, reinforcement_count: 1)
  end

  it 'persists only the captured generation and keeps later edits, deletes and inserts pending' do
    first = add_trace(text: 'one')
    second = add_trace(text: 'two')
    third = nil
    allow(store).to receive(:persist_trace).and_wrap_original do |method, **args|
      row = method.call(**args)
      if args[:id] == second
        store.write_trace(trace: store.trace(trace_id: first).merge(confidence: 0.78))
        store.delete_trace(trace_id: second)
        third = add_trace(text: 'three')
      end
      row
    end
    expect(store.flush).to be(true)
    expect(store.pending_changes?).to be(true)
    expect(store.trace(trace_id: second)).to be_nil
    expect(store.trace(trace_id: first)).to include(confidence: 0.78)
    expect(described_class.new.traces.keys).to contain_exactly(first, second)
    expect(store.flush).to be(true)
    expect(store.pending_changes?).to be(false)
    reopened = described_class.new
    expect(reopened.traces.keys).to contain_exactly(first, third)
    expect(reopened.trace(trace_id: first)).to include(confidence: 0.78)
  end

  it 'subtracts only the coactivations accepted by that commit' do
    a = add_trace(text: 'one')
    b = add_trace(text: 'two')
    store.record_coactivation!(trace_id_a: a, trace_id_b: b)
    allow(store).to receive(:persist_link).and_wrap_original do |method, **args|
      method.call(**args).tap { store.record_coactivation!(trace_id_a: b, trace_id_b: a) }
    end
    store.flush
    expect(described_class.new.associations[a][b]).to eq(1)
    expect(store.associations[a][b]).to eq(2)
    expect(store.pending_changes?).to be(true)
    allow(store).to receive(:persist_link).and_call_original
    2.times { store.flush }
    expect(described_class.new.associations[a][b]).to eq(2)
    expect(store.pending_changes?).to be(false)
  end

  it 'keeps dirty data and link increments after an enclosing rollback and never applies them twice' do
    a = add_trace(text: 'one')
    b = add_trace(text: 'two')
    store.record_coactivation!(trace_id_a: a, trace_id_b: b)
    db.transaction(mode: :immediate) do
      store.flush
      expect(store.pending_changes?).to be(true)
      expect { store.flush }.to raise_error(conflict, /awaiting commit/)
      raise Sequel::Rollback
    end
    expect(described_class.new.count).to eq(0)
    expect(store.pending_changes?).to be(true)
    store.flush
    expect(described_class.new.associations[a][b]).to eq(1)
    expect(store.pending_changes?).to be(false)
  end

  it 'rolls back a failed savepoint even if the caller handles the error and commits' do
    add_trace(text: 'first')
    second = add_trace(text: 'second')
    allow(store).to receive(:persist_trace).and_wrap_original do |method, **args|
      raise IOError, 'storage unavailable' if args[:id] == second

      method.call(**args)
    end
    db.transaction(mode: :immediate) do
      expect { store.flush }.to raise_error(IOError, /unavailable/)
      expect(rows_for_store).to be_empty
    end
    expect(store.pending_changes?).to be(true)
    allow(store).to receive(:persist_trace).and_call_original
    store.flush
    expect(described_class.new.count).to eq(2)
  end

  %i[reinforce retrieve_and_reinforce].each do |action|
    it "prevents #{action} from reviving a forgotten trace read before deletion" do
      id = add_trace(text: 'forgettable')
      store.flush
      allow(store).to receive(:write_trace).and_wrap_original do |method, **args|
        store.delete_trace(trace_id: id)
        store.flush
        method.call(**args)
      end
      result = action == :reinforce ? client.reinforce(trace_id: id) : client.retrieve_and_reinforce(trace_ids: [id])
      expect(result).to include(success: false, reason: :persistence_failed)
      expect(store.trace(trace_id: id)).to be_nil
      expect(described_class.new.count).to eq(0)
    end
  end

  it 'does not overwrite a deleted and reinserted physical row with the same trace identifier' do
    id = add_trace(text: 'first')
    store.flush
    fresh = described_class.new
    fresh.delete_trace(trace_id: id)
    fresh.flush
    replacement = helper.new_trace(type: :semantic, content_payload: 'different').merge(trace_id: id)
    fresh.write_trace(trace: replacement)
    fresh.flush
    store.write_trace(trace: store.trace(trace_id: id).merge(confidence: 0.7))
    expect { store.flush }.to raise_error(conflict)
    expect(store.pending_changes?).to be(true)
    expect(described_class.new.trace(trace_id: id)).to include(content_payload: 'different')
  end

  it 'rolls back quota eviction if a selected trace is protected during the write' do
    2.times { add_trace(text: 'evidence') }
    store.flush
    protected_id = nil
    quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 1)
    allow(store).to receive(:persist_deletes).and_wrap_original do |method, **args|
      method.call(**args)
      protected_id = args[:trace_ids].first
      store.write_trace(trace: store.trace(trace_id: protected_id).merge(unresolved: true))
    end
    result = store.enforce_trace_limit!(quota: quota, batch_size: 1, scheduled: true)
    expect(result).to eq(evicted: 0, within_limits: false)
    expect(described_class.new.count).to eq(2)
    allow(store).to receive(:persist_deletes).and_call_original
    store.flush
    expect(store.enforce_trace_limit!(quota: quota, batch_size: 1, scheduled: true)).to eq(evicted: 1, within_limits: true)
    expect(described_class.new.trace(trace_id: protected_id)).to include(unresolved: true)
  end

  it 'refuses a stale snapshot and preserves edits that arrive while it is being decoded' do
    id = add_trace(text: 'existing')
    store.flush
    snapshot = helper.new_trace(type: :semantic, content_payload: 'snapshot')
    allow(helper).to receive(:normalize_trace_affect).and_wrap_original do |method, input|
      store.delete_trace(trace_id: id) if input.equal?(snapshot)
      method.call(input)
    end
    expect(store.restore_traces!(traces: [snapshot])).to be(false)
    expect(store.restore_traces!(traces: [snapshot])).to be(false)
    store.flush
    expect(described_class.new.count).to eq(0)
  end

  it 'lets another caller publish the default while the first candidate is loading' do
    winner = nil
    building = false
    allow(trace_module).to receive(:create_store).and_wrap_original do |build, **args|
      unless building
        building = true
        expect(trace_module.cached_store).to be_nil
        winner = trace_module.shared_store
        winner.write_trace(trace: helper.new_trace(type: :semantic, content_payload: 'ready'))
      end
      build.call(**args)
    end
    result = trace_module.shared_store
    expect(result).to equal(winner)
    expect(result.count).to eq(1)
    expect(result.pending_changes?).to be(true)
  end

  it 'retains a boot binding established while the default store was loading' do
    boot = { agent_id: 'host', generation: Object.new.freeze }
    writer = Legion::Extensions::Agentic::Memory::Trace::Client.new
    expect(writer.store_trace(type: :semantic, agent_id: 'host', content_payload: 'hosted')).to include(success: true)
    allow(trace_module).to receive(:create_store).and_wrap_original do |build, **args|
      trace_module.bind_maintenance!(boot: boot)
      build.call(**args)
    end
    trace_module.shared_store
    Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation.decay_cycle(scheduled: true)
    expect(trace_module.last_maintenance_summary(**boot)).to include(total: 1)
  end

  it 'does not publish a candidate made obsolete by a reset during hydration' do
    allow(trace_module).to receive(:create_store).and_wrap_original do |build, **args|
      build.call(**args).tap { trace_module.reset_store! }
    end
    expect { trace_module.shared_store }.to raise_error(conflict)
    expect(trace_module.cached_store).to be_nil
  end
end
