# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::Maintenance do
  include_context 'with local memory SQLite'

  let(:store_class) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store }
  let(:store) { store_class.new }
  let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store) }
  let(:trace) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }

  def seed(count:, **attrs)
    ids = Array.new(count) do |i|
      row = trace.new_trace(type: :episodic, content_payload: { event: "measurement #{i}" })
      store.write_trace(trace: row.merge(attrs))
    end
    expect(store.flush).to be(true)
    ids
  end

  def in_batches(size:, &)
    Legion::Settings.with_overlay({ extensions: { agentic: { memory: { trace: { local_batch_size: size } } } } }, &)
  end

  it 'releases the writer and store mutex between slices, preserving all values after restart' do
    ids = seed(count: 5)
    slices = []
    allow(store).to receive(:maintain_batch).and_wrap_original do |method, traces:, &block|
      result = method.call(traces: traces, &block)
      slices << traces.size
      expect(db.in_transaction?).to be(false)
      expect(store.count).to eq(5)
      result
    end
    expect(store).not_to receive(:serialize_trace_for_db)
    in_batches(size: 2) { expect(client.decay_cycle(tick_count: 10)).to include(decayed: 5, pruned: 0) }
    expect(slices).to eq([2, 2, 1])
    reloaded = store_class.new
    ids.each do |id|
      expect(reloaded.trace(trace_id: id)[:strength]).to be_within(1e-12).of(store.trace(trace_id: id)[:strength])
      expect(reloaded.trace(trace_id: id)[:strength]).to be < trace.new_trace(type: :episodic, content_payload: {})[:strength]
    end
  end

  it 'does not overwrite an ordinary write waiting for an explicit flush' do
    first, second = seed(count: 2)
    store.write_trace(trace: store.trace(trace_id: second).merge(content_payload: { event: 'pending' }))
    expect(client.decay_cycle(tick_count: 10)).to include(decayed: 1)
    reader = store_class.new
    expect(reader.trace(trace_id: second)[:content_payload]).to eq(event: 'measurement 1')
    expect(reader.trace(trace_id: first)[:strength]).to be < reader.trace(trace_id: second)[:strength]
    expect(store.flush).to be(true)
    expect(store_class.new.trace(trace_id: second)[:content_payload]).to eq(event: 'pending')
  end

  it 'does not recreate deleted records or decay a changed reinforcement from another store' do
    gone, changed, other = seed(count: 3)
    writer = store_class.new
    writer.delete_trace(trace_id: gone)
    writer.write_trace(trace: writer.trace(trace_id: changed).merge(last_reinforced: Time.now.utc + 1, reinforcement_count: 2))
    writer.flush
    expect(client.decay_cycle(tick_count: 100)).to include(decayed: 1)
    reader = store_class.new
    expect(reader.trace(trace_id: gone)).to be_nil
    expect(reader.trace(trace_id: changed)[:reinforcement_count]).to eq(2)
    expect(reader.trace(trace_id: other)[:strength]).to be < reader.trace(trace_id: changed)[:strength]
  end

  it 'keeps the previous in-memory and durable value after an aborted batch and accepts a retry' do
    id = seed(count: 1).first
    initial = store.trace(trace_id: id)[:strength]
    allow(store).to receive(:write_maintenance!).and_wrap_original do |method, **options|
      method.call(**options)
      raise Sequel::DatabaseError, 'write failed'
    end
    expect { client.decay_cycle(tick_count: 120) }.to raise_error(Legion::Extensions::Agentic::Memory::Trace::StorageError)
    expect(store.trace(trace_id: id)[:strength]).to eq(initial)
    expect(store_class.new.trace(trace_id: id)[:strength]).to eq(initial)
    allow(store).to receive(:write_maintenance!).and_call_original
    expect(client.decay_cycle(tick_count: 120)).to include(decayed: 1)
    expect(store_class.new.trace(trace_id: id)[:strength]).to be < initial
  end

  it 'prunes all expired rows in a slice without removing firmware or its unrelated links' do
    first, second = seed(count: 2, strength: 0.001, peak_strength: 0.001)
    permanent = store.write_trace(trace: trace.new_trace(type: :firmware, content_payload: { directive_text: 'stay' }))
    store.record_coactivation!(trace_id_a: first, trace_id_b: permanent)
    store.flush
    expect(client.decay_cycle(tick_count: 5)).to include(pruned: 2, decayed: 0)
    expect(store.all_traces.map { |row| row[:trace_id] }).to eq([permanent])
    expect(store_class.new.all_traces).to contain_exactly(include(trace_id: permanent, associated_traces: []))
    expect(store.trace(trace_id: second)).to be_nil
  end

  it 'moves old traces to the right tier without rewriting the payload' do
    id = seed(count: 1, last_reinforced: Time.now.utc - (200 * 86_400)).first
    expect(client.migrate_tier).to include(migrated: 1)
    expect(client.migrate_tier).to include(migrated: 0)
    expect(store_class.new.trace(trace_id: id)).to include(storage_tier: :cold, content_payload: { event: 'measurement 0' })
  end

  it 'stops at a batch boundary on shutdown without reporting a complete sweep' do
    seed(count: 3)
    before_stop = Legion::Settings[:client].dup
    allow(store).to receive(:maintain_batch).and_wrap_original do |method, **kwargs, &block|
      method.call(**kwargs, &block).tap { Legion::Settings[:client][:shutting_down] = true }
    end
    in_batches(size: 1) do
      expect(client.decay_cycle(tick_count: 5)).to include(deferred: true, reason: :shutting_down, decayed: 1)
    end
    expect(store).to have_received(:maintain_batch).once
    expect(client.decay_cycle(maintenance: false)[:maintained_at]).to be_nil
  ensure
    Legion::Settings[:client].replace(before_stop)
  end
end
