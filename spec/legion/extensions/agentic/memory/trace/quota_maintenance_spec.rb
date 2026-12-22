# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation, '#enforce_quota' do
  include_context 'with local memory SQLite'

  let(:store_class) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store }
  let(:store) { store_class.new }
  let(:runner) { Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store) }

  def seed(count:, backend: store, unresolved: false, **)
    ids = Array.new(count) do |index|
      trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
        type: :episodic, content_payload: { event: index }, partition_id: backend.partition_id, confidence: (count - index).fdiv(count), unresolved: unresolved
      )
      backend.write_trace(trace: trace.merge(last_reinforced: Time.utc(2026, 1, 1) + index))
    end
    expect(backend.flush).to be(true)
    ids
  end

  def with_quota(policy: :lru, limit: 2, size: 2, &)
    config = { quota: { max_traces: limit, eviction: policy }, trace: { local_batch_size: size } }
    Legion::Settings.with_overlay({ extensions: { agentic: { memory: config } } }, &)
  end

  it 'reduces 10,004 traces to the default limit without losing unresolved evidence' do
    ids = seed(count: 10_004, unresolved: true)
    expect(runner.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked, evicted: 0, within_limits: false)
    expect(store_class.new.count).to eq(10_004)
    ids[1, 4].each { |id| store.write_trace(trace: store.trace(trace_id: id).merge(unresolved: false)) }
    store.flush

    expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 4, within_limits: true)
    reader = store_class.new
    expect(reader.count).to eq(10_000)
    expect(reader.trace(trace_id: ids.first)).to include(unresolved: true, content_payload: { event: 0 })
    ids[1, 4].each { |id| expect(reader.trace(trace_id: id)).to be_nil }
    expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 0, within_limits: true)
  end

  it 'rejects a staged quota deletion if the record becomes unresolved before flush' do
    first = seed(count: 3).first
    quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 2)
    expect(quota.enforce!(store: store)).to eq(1)
    writer = store_class.new
    writer.write_trace(trace: writer.trace(trace_id: first).merge(unresolved: true))
    writer.flush
    expect { store.flush }.to raise_error(Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict)
    reader = store_class.new
    expect(reader.count).to eq(3)
    expect(reader.trace(trace_id: first)).to include(unresolved: true)
  end

  %i[lru lowest_confidence].each do |policy|
    it "rechecks unresolved evidence from another writer before #{policy} eviction" do
      ids = seed(count: 4)
      ids.reverse! if policy == :lowest_confidence
      writer = store_class.new
      writer.write_trace(trace: writer.trace(trace_id: ids.first).merge(unresolved: true))
      writer.flush

      with_quota(policy: policy) do
        expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 2, within_limits: true)
      end
      reader = store_class.new
      expect(reader.all_traces.map { |row| row[:trace_id] }).to contain_exactly(ids.first, ids.last)
      expect(reader.trace(trace_id: ids.first)[:unresolved]).to be(true)
    end

    it "evicts one configured #{policy} batch per scheduled call and resumes after restart" do
      ids = seed(count: 7)
      ids.reverse! if policy == :lowest_confidence
      with_quota(policy: policy) do
        expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 2, within_limits: false)
        expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids.drop(2))
        fresh = store_class.new
        expect(described_class.enforce_quota(store: fresh, scheduled: true)).to include(evicted: 2, within_limits: false)
        expect(described_class.enforce_quota(store: fresh, scheduled: true)).to include(evicted: 1, within_limits: true)
        expect(described_class.enforce_quota(store: fresh, scheduled: true)).to include(evicted: 0, within_limits: true)
        expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids.last(2))
      end
    end
  end

  it 'ranks legacy local times, explicit offsets, missing timestamps and microseconds by instant then ID' do
    stamps = [
      nil, Time.at(0).localtime.strftime('%Y-%m-%d %H:%M:%S.%6N'),
      '2026-01-01T04:00:00.000000-07:00', '2026-01-01T09:00:00.000000Z',
      '2026-01-01 23:00:00.000000', '2026-01-01T01:00:00.000000Z',
      '2026-01-02T12:00:00.999999Z', '2026-01-02T12:00:00.999998Z',
      '2026-01-02T12:00:01.000000Z'
    ]
    rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
    seed(count: stamps.size).zip(stamps).each { |id, stamp| rows.where(trace_id: id).update(last_reinforced: stamp) }
    order = store_class.new.all_traces.sort_by { |trace| [trace[:last_reinforced] || Time.at(0), trace[:trace_id]] }
    ids = order.map { |row| row[:trace_id] }
    with_quota(limit: 1, size: 1) do
      (ids.size - 1).times do
        expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1)
        ids.shift
        expect(rows.select_map(:trace_id)).to match_array(ids)
      end
    end
  end

  it 'honors the full target for an explicit enforcement' do
    seed(count: 7)
    with_quota { expect(runner.enforce_quota).to include(success: true, evicted: 5, within_limits: true) }
    expect(store_class.new.count).to eq(2)
  end

  it 'checks the remaining overage after another writer removes a different record' do
    first, second, last = seed(count: 3)
    writer = store_class.new
    writer.delete_trace(trace_id: last)
    writer.flush
    with_quota { expect(runner.enforce_quota(scheduled: true)).to include(evicted: 0, within_limits: true) }
    expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to contain_exactly(first, second)
  end

  it 'makes progress after a stale first candidate and sees other writers without reloading the runner' do
    ids = seed(count: 4)
    writer = store_class.new
    writer.delete_trace(trace_id: ids.first)
    writer.flush
    with_quota(size: 1) do
      expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1, within_limits: true)
      seed(count: 2, backend: store_class.new)
      expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1, within_limits: false)
      expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1, within_limits: true)
      expect(store_class.new.count).to eq(2)
    end
  end

  it 'reports staged overage but does not evict a committed record to make room for an uncommitted insert' do
    seed(count: 2)
    store.write_trace(trace: Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(type: :semantic, content_payload: {}))
    with_quota { expect(runner.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked, evicted: 0, within_limits: false) }
    expect(store.count).to eq(3)
    expect(store_class.new.count).to eq(2)
  end

  it 'rechecks the firmware flag and confidence even when the reinforcement time did not change' do
    ids = seed(count: 4)
    writer = store_class.new
    writer.write_trace(trace: writer.trace(trace_id: ids.last).merge(confidence: 1.0))
    writer.write_trace(trace: writer.trace(trace_id: ids[-2]).merge(trace_type: :firmware))
    writer.flush
    with_quota(policy: :lowest_confidence, limit: 3) { expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1, within_limits: true) }
    expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to contain_exactly(ids.first, ids[-2], ids.last)
  end

  it 'leaves pending edits and coactivations to the writer' do
    first, second, third = seed(count: 3)
    store.write_trace(trace: store.trace(trace_id: first).merge(content_payload: { event: 'pending' }))
    store.record_coactivation!(trace_id_a: second, trace_id_b: third)
    with_quota(limit: 1) { expect(runner.enforce_quota(scheduled: true)).to include(evicted: 0, within_limits: false) }
    reader = store_class.new
    expect(reader.trace(trace_id: first)[:content_payload]).to eq(event: 0)
    expect(reader.associations).to be_empty
    expect(store.flush).to be(true)
    reader = store_class.new
    expect(reader.trace(trace_id: first)[:content_payload]).to eq(event: 'pending')
    expect(reader.associations[second][third]).to eq(1)
  end

  it 'does not report success or discard in-memory state when the write rolls back' do
    first = seed(count: 3).first
    allow(store).to receive(:persist_deletes).and_wrap_original do |method, **options|
      method.call(**options)
      raise Sequel::DatabaseError, 'write failed'
    end
    with_quota do
      expect(runner.enforce_quota(scheduled: true)).to include(success: false, reason: :persistence_failed)
      expect(store.trace(trace_id: first)).not_to be_nil
      expect(store_class.new.trace(trace_id: first)).not_to be_nil
      allow(store).to receive(:persist_deletes).and_call_original
      expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1, within_limits: true)
    end
  end

  it 'removes evicted family links from the same live store and allows a subsequent edit' do
    first, second, third = seed(count: 3)
    store.write_trace(trace: store.trace(trace_id: second).merge(parent_trace_id: first))
    store.write_trace(trace: store.trace(trace_id: third).merge(child_trace_ids: [first, second]))
    store.flush
    with_quota { expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1) }
    expect(store.trace(trace_id: second)[:parent_trace_id]).to be_nil
    expect(store.trace(trace_id: third)[:child_trace_ids]).to eq([second])
    store.write_trace(trace: store.trace(trace_id: second).merge(parent_trace_id: third))
    store.write_trace(trace: store.trace(trace_id: third).merge(child_trace_ids: []))
    expect(store.flush).to be(true)
    reader = store_class.new
    expect(reader.trace(trace_id: second)[:parent_trace_id]).to eq(third)
    expect(reader.trace(trace_id: third)[:child_trace_ids]).to eq([])
  end

  it 'cannot restore deleted references from legacy aliases during the next ordinary save' do
    first, second, third = seed(count: 3)
    record = store.trace(trace_id: second).except(:parent_trace_id, :child_trace_ids).merge(parent_id: first, child_ids: [first, third])
    store.write_trace(trace: record)
    store.flush
    with_quota { expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1) }
    store.write_trace(trace: store.trace(trace_id: second).merge(content_payload: { event: 'edited' }))
    expect(store.flush).to be(true)
    row = Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: second).first
    expect(row[:parent_id]).to be_nil
    expect(Legion::JSON.load(row[:child_ids])).to eq([third])
  end

  it 'rejects a mismatched scope before applying the public quota' do
    seed(count: 3)
    with_quota do
      expect(runner.enforce_quota(agent_id: 'other', identity: 'different')).to include(success: false, reason: :scope_mismatch)
    end
    expect(store_class.new.count).to eq(3)
  end

  it 'checks the current overage without committing a staged deletion' do
    ids = seed(count: 5)
    store.delete_trace(trace_id: ids.last)
    writer = store_class.new
    writer.delete_trace(trace_id: ids[-2])
    writer.flush
    with_quota { expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1, within_limits: false) }
    expect(store_class.new.trace(trace_id: ids.last)).not_to be_nil
    expect(store.flush).to be(true)
    expect(store_class.new.count).to eq(2)
  end

  it 'honors a changed owner and reinforcement when choosing the next eligible record' do
    ids = seed(count: 4)
    rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
    rows.where(trace_id: ids.first).update(domain_tags: Legion::JSON.dump(['owner:other']))
    writer = store_class.new
    writer.write_trace(trace: writer.trace(trace_id: ids[1]).merge(last_reinforced: Time.utc(2026, 2, 1)))
    writer.flush
    with_quota { expect(runner.enforce_quota(scheduled: true)).to include(evicted: 1, within_limits: true) }
    expect(rows.select_map(:trace_id)).to contain_exactly(ids.first, ids[1], ids.last)
    expect(store_class.new.trace(trace_id: ids[1])).not_to be_nil
  end

  it 'protects public records and other partners in the same partition' do
    mine = store_class.new(partition_id: 'local', identity: 'first')
    other = store_class.new(partition_id: 'local', identity: 'second')
    [mine, other].each do |backend|
      3.times do |index|
        record = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
          type: :semantic, content_payload: { event: index }, partition_id: 'local', domain_tags: ["owner:#{backend.identity}"]
        )
        backend.write_trace(trace: record)
      end
      backend.flush
    end
    seed(count: 3, backend: store_class.new(partition_id: 'local'))
    with_quota do
      expect(described_class.enforce_quota(store: mine, scheduled: true)).to include(success: false, reason: :identity_required)
      result = described_class.enforce_quota(store: mine, agent_id: 'local', identity: 'first', scheduled: true)
      expect(result).to include(success: true, within_limits: true, evicted: 1)
    end
    expect(store_class.new(partition_id: 'local', identity: 'first').count).to eq(2)
    expect(store_class.new(partition_id: 'local', identity: 'second').count).to eq(3)
    expect(store_class.new(partition_id: 'local').count).to eq(3)
  end

  it 'reports an outstanding overage if only firmware remains' do
    2.times do
      record = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(type: :firmware, content_payload: {})
      store.write_trace(trace: record)
    end
    store.flush
    with_quota(limit: 1) { expect(runner.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked, evicted: 0, within_limits: false) }
    expect(store_class.new.count).to eq(2)
  end

  it 'keeps committed progress and reports a blocked quota until evidence is resolved' do
    ids = seed(count: 4)
    ids.first(3).each { |id| store.write_trace(trace: store.trace(trace_id: id).merge(unresolved: true)) }
    store.flush

    with_quota do
      expect(runner.enforce_quota).to include(success: false, reason: :quota_blocked, evicted: 1, within_limits: false)
      expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids.first(3))
      expect(runner.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked, evicted: 0, within_limits: false)
      store.write_trace(trace: store.trace(trace_id: ids.first).merge(unresolved: false))
      store.flush
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 1, within_limits: true)
      expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids[1, 2])
    end
  end

  it 'stops an explicit sweep between committed batches on shutdown' do
    seed(count: 6)
    before_stop = Legion::Settings[:client].dup
    allow(store).to receive(:evict_local_batch!).and_wrap_original do |method, **options|
      method.call(**options).tap { Legion::Settings[:client][:shutting_down] = true }
    end
    with_quota { expect(runner.enforce_quota).to include(deferred: true, reason: :shutting_down, evicted: 2) }
    expect(store_class.new.count).to eq(4)
  ensure
    Legion::Settings[:client].replace(before_stop)
  end

  it 'does not start an eviction during shutdown' do
    seed(count: 3)
    with_quota do
      Legion::Settings.with_overlay(client: { shutting_down: true }) do
        expect(runner.enforce_quota(scheduled: true)).to include(deferred: true, reason: :shutting_down)
      end
    end
    expect(store_class.new.count).to eq(3)
  end
end
