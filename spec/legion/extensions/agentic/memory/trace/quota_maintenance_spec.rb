# frozen_string_literal: true

require 'logger'
require 'stringio'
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

  def seed_payloads(payloads:, backend: store, **)
    tags = backend.identity ? ["owner:#{backend.identity}"] : []
    ids = payloads.each_with_index.map do |payload, index|
      row = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
        type: :semantic, content_payload: payload, domain_tags: tags, partition_id: backend.partition_id, confidence: index.fdiv(payloads.size)
      )
      backend.write_trace(trace: row.merge(last_reinforced: Time.utc(2026, 1, 1) + index))
    end
    expect(backend.flush).to be(true)
    ids
  end

  def with_quota(policy: :lru, limit: 2, size: 2, bytes: nil, page_size: nil, &)
    config = { quota: { max_traces: limit, max_bytes: bytes, eviction: policy, ranking_page_size: page_size }.compact, trace: { local_batch_size: size } }
    Legion::Settings.with_overlay({ extensions: { agentic: { memory: config } } }, &)
  end

  it 'keeps the globally oldest traces from separate pages eligible and seeks across sparse IDs' do
    ids = seed(count: 7)
    rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
    ids.zip([4, 0, 6, 1, 5, 2, 3]).each do |id, seconds|
      rows.where(trace_id: id).update(last_reinforced: (Time.utc(2026, 1, 1) + seconds).iso8601(6))
    end
    rows.where(trace_id: ids.drop(3)).update(id: Sequel[:id] + 1_000_000_000)
    io = StringIO.new
    logger = Logger.new(io)
    db.loggers << logger
    with_quota(limit: 4, size: 3, page_size: 2) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 3, within_limits: true)
    end
    expect(rows.select_map(:trace_id)).to match_array(ids.values_at(0, 2, 4, 6))
    # Four occupied ID ranges, with previous winners carried into the last three.
    expect(io.string.lines.grep(/UNION ALL/).size).to eq(3)
  ensure
    db.loggers.delete(logger) if logger
  end

  it 'shares one eviction allowance across count and byte ranking on one-row pages' do
    ids = seed_payloads(payloads: ['', 'é', 'aa', '漢', 'xyz', 'zz'])
    with_quota(limit: 4, size: 4, bytes: 6, page_size: 1) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 4, within_limits: true)
    end
    expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids.last(2))
  end

  it 'validates the page size only for scheduled LRU selection' do
    ids = seed(count: 4)
    [0, 1.5, 10_001].each do |invalid|
      with_quota(page_size: invalid) do
        expect { runner.enforce_quota(scheduled: true) }.to raise_error(ArgumentError, /quota.ranking_page_size/)
      end
    end
    expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids)
    with_quota(policy: :lowest_confidence, limit: 3, page_size: 0) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 1)
    end
    with_quota(page_size: 0) { expect(runner.enforce_quota).to include(success: true, evicted: 1) }
  end

  it 'measures exact stored content bytes and skips empty traces for byte-only overage' do
    document = { note: '日' }
    cap = Legion::JSON.dump(document).bytesize + 2
    blank, large, small, structured = seed_payloads(payloads: ['', '日本', "é\0", document])
    expect(store_class.new.total_bytes).to eq(cap + 6)
    with_quota(limit: 10, bytes: cap, size: 1) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 1, within_limits: true)
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 0, within_limits: true)
    end
    reader = store_class.new
    expect(reader.total_bytes).to eq(cap)
    expect(reader.trace(trace_id: large)).to be_nil
    expect(reader.all_traces.map { |row| row[:trace_id] }).to contain_exactly(blank, small, structured)
  end

  it 'accounts for the bytes reclaimed by the count limit before ranking additional candidates' do
    ids = seed_payloads(payloads: %w[é β old last])
    with_quota(limit: 3, bytes: 7, size: 2, policy: :lowest_confidence) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 2, within_limits: true)
    end
    expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids.last(2))
    with_quota(limit: 1, bytes: 4) { expect(runner.enforce_quota).to include(success: true, evicted: 1, within_limits: true) }
    expect(store_class.new.total_bytes).to eq(4)
  end

  it 'bounds byte-only eviction per scheduled tick and resumes from current storage after restart' do
    ids = seed_payloads(payloads: %w[a b c d e f])
    with_quota(limit: 10, bytes: 1, page_size: 1) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 2, within_limits: false)
      fresh = store_class.new
      expect(fresh.total_bytes).to eq(4)
      expect(described_class.enforce_quota(store: fresh)).to include(success: true, evicted: 3, within_limits: true)
    end
    expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to eq([ids.last])
  end

  it 'does not use a stale writer view or reclaim pending changes prematurely' do
    large, small = seed_payloads(payloads: %w[oversize x])
    other = store_class.new
    other.write_trace(trace: other.trace(trace_id: large).merge(content_payload: 'a'))
    other.flush
    with_quota(bytes: 2) do
      expect(runner.enforce_quota(scheduled: true)).to include(evicted: 0, within_limits: true)
      other.write_trace(trace: other.trace(trace_id: small).merge(content_payload: 'pending'))
      expect(described_class.enforce_quota(store: other)).to include(reason: :quota_blocked, evicted: 0)
      other.flush
      other.write_trace(trace: other.trace(trace_id: small).merge(content_payload: 'b'))
      expect(described_class.enforce_quota(store: other)).to include(reason: :quota_blocked, evicted: 0)
      other.delete_trace(trace_id: small)
      expect(described_class.enforce_quota(store: other)).to include(reason: :quota_blocked, evicted: 0)
      expect(store_class.new.count).to eq(2)
      other.flush
      expect(runner.enforce_quota(scheduled: true)).to include(evicted: 0, within_limits: true)
    end
    expect(store_class.new.trace(trace_id: large)).to include(content_payload: 'a')
  end

  it 'checks protected status and byte usage only within the selected private scope' do
    mine = store_class.new(partition_id: 'local', identity: 'a')
    peer = store_class.new(partition_id: 'local', identity: 'a:b')
    other = store_class.new(partition_id: 'other', identity: 'a')
    shared = store_class.new(partition_id: 'local')
    [peer, other, shared].each { |backend| seed_payloads(payloads: ['untouched'], backend: backend) }
    first, second, last = seed_payloads(payloads: %w[firmware unresolved old], backend: mine)
    writer = store_class.new(partition_id: 'local', identity: 'a')
    writer.write_trace(trace: writer.trace(trace_id: first).merge(trace_type: :firmware))
    writer.write_trace(trace: writer.trace(trace_id: second).merge(unresolved: true))
    writer.flush
    with_quota(limit: 10, bytes: 1, page_size: 1) do
      options = { store: mine, agent_id: 'local', identity: 'a', scheduled: true }
      expect(runner.enforce_quota(**options)).to include(success: false, reason: :quota_blocked, evicted: 1)
      expect(runner.enforce_quota(**options)).to include(success: false, reason: :quota_blocked, evicted: 0)
    end
    expect(store_class.new(partition_id: 'local', identity: 'a').trace(trace_id: last)).to be_nil
    expect(store_class.new(partition_id: 'local', identity: 'a').total_bytes).to eq('firmwareunresolved'.bytesize)
    [peer, other, shared].each do |backend|
      expect(store_class.new(partition_id: backend.partition_id, identity: backend.identity).total_bytes).to eq('untouched'.bytesize)
    end
  end

  it 'stages exact bytes for explicit Quota callers without using an eviction estimate' do
    ids = seed_payloads(payloads: ['oversized' * 100, 'b', 'c'])
    quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_bytes: 2)
    expect(quota.enforce!(store)).to eq(1)
    expect(quota.within_limits?(store)).to be(true)
    expect(store_class.new.count).to eq(3)
    expect(store.flush).to be(true)
    expect(store_class.new.all_traces.map { |row| row[:trace_id] }).to match_array(ids.last(2))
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
    with_quota(limit: 1, size: 1, page_size: 2) do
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

  [false, true].each do |busy|
    it "sanitizes a #{busy ? 'busy' : 'failed'} quota write before native exception reporting" do
      seed(count: 3)
      error = Sequel::DatabaseError.new('private quota marker')
      error.wrapped_exception = SQLite3::BusyException.new('private quota marker') if busy
      allow(store).to receive(:persist_deletes).and_raise(error)
      receiver = busy ? store : runner
      expect(receiver).to receive(:handle_exception) do |sanitized, **options|
        expect(sanitized).to be_a(Legion::Extensions::Agentic::Memory::Trace::StorageError)
        expect(sanitized.backtrace).to all(match(%r{\Alegion/.*\.rb:\d+\z}))
        expect([sanitized.message, sanitized.backtrace, options].inspect).not_to include('private quota marker')
        expect(options).to include(level: :warn, scheduled: true, error_class: 'Sequel::DatabaseError',
                                   operation: busy ? :memory_quota_deferred : :memory_quota)
      end
      with_quota do
        expect(runner.enforce_quota(scheduled: true)).to include(reason: busy ? :writer_busy : :persistence_failed)
      end
    end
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
