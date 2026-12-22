# frozen_string_literal: true

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore do
  let(:cache) { {} }
  let(:trace_helper) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }

  before do
    allow(Legion::Cache).to receive(:get) do |key, **|
      Marshal.load(cache[key]) if cache.key?(key) # rubocop:disable Security/MarshalLoad -- Bytes are produced only by this isolated fixture.
    end
    allow(Legion::Cache).to receive(:set) do |key, value, **|
      cache[key] = Marshal.dump(value)
      true
    end
    allow(Legion::Cache).to receive(:delete) { |key, **| cache.delete(key) }
  end

  it 'keeps legacy log keys out of readable history without deleting them from the index' do
    raw = trace_helper.new_trace(type: :episodic, content_payload: '[System] sample', domain_tags: %w[error system], unresolved: true)
    backend = described_class.new
    prefix = "legion:memory:partition:#{backend.partition_id}:"
    backend.cache_set("#{prefix}index", [raw[:trace_id]])
    backend.cache_set("#{prefix}trace:#{raw[:trace_id]}", raw)
    backend.reload
    expect(backend.trace(trace_id: raw[:trace_id])).to be_nil
    expect(backend.quota_count).to eq(1)
    expect(backend.count).to eq(0)
    clean = raw.merge(trace_id: 'next', content_payload: 'operator account')
    expect(backend.write_trace(trace: clean)).to eq('next')
    backend.flush
    reader = described_class.new
    expect(reader.all_traces).to contain_exactly(include(trace_id: 'next'))
    expect(reader.quota_count).to eq(2)
  end

  it 'removes only one scheduled batch and persists its surviving links' do
    backend = described_class.new(partition_id: 'quota')
    ids = Array.new(5) do |index|
      record = trace_helper.new_trace(type: :semantic, content_payload: { event: index }, partition_id: 'quota')
      backend.write_trace(trace: record.merge(last_reinforced: Time.utc(2026, 1, 1) + index))
    end
    Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold].times do
      ids.first(3).each { |id| backend.record_coactivation!(trace_id_a: id, trace_id_b: ids.last) }
    end
    backend.flush
    runner = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: backend)
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { quota: { max_traces: 1 }, trace: { local_batch_size: 2 } } } }) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, evicted: 2, within_limits: false)
    end
    reader = described_class.new(partition_id: 'quota')
    expect(reader.count).to eq(3)
    expect(reader.trace(trace_id: ids.last)[:associated_traces]).to eq([ids[2]])
    expect(reader.associated_traces(trace_id: ids.last).map { |trace| trace[:trace_id] }).to eq([ids[2]])
  end

  it 'reports failed index writes and retries even when the cache key is already gone' do
    backend = described_class.new
    3.times { backend.write_trace(trace: trace_helper.new_trace(type: :semantic, content_payload: {})) }
    backend.flush
    runner = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: backend)
    fail_index = true
    allow(backend).to receive(:cache_set).and_wrap_original do |method, key, value, **options|
      next false if fail_index && key.end_with?('index')

      method.call(key, value, **options)
    end
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { quota: { max_traces: 2 } } } }) do
      expect(runner.enforce_quota(scheduled: true)).to include(success: false, reason: :persistence_failed)
      fail_index = false
      expect(runner.enforce_quota(scheduled: true)).to include(success: true, within_limits: true)
      expect(backend).to have_received(:cache_set).with(/index\z/, anything, ttl: anything).twice
    end
    expect(described_class.new.count).to eq(2)
  end

  quota_cases = [[:semantic, 0.9], [:episodic, 0.1], [:procedural, 0.8]].freeze
  %i[lru lowest_confidence].each do |policy|
    it "preserves unresolved cached evidence and reports a blocked #{policy} quota" do
      backend = described_class.new
      open_trace = trace_helper.new_trace(type: :episodic, content_payload: {}, unresolved: true, confidence: 0.0)
      backend.write_trace(trace: open_trace.merge(last_reinforced: Time.at(0)))
      backend.write_trace(trace: trace_helper.new_trace(type: :firmware, content_payload: {}))
      backend.write_trace(trace: trace_helper.new_trace(type: :semantic, content_payload: {}))
      backend.flush
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: backend)
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { quota: { max_traces: 1, eviction: policy } } } }) do
        expect(client.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked, evicted: 1, within_limits: false)
      end
      reader = described_class.new
      expect(reader.count).to eq(2)
      expect(reader.trace(trace_id: open_trace[:trace_id])).to include(unresolved: true)
    end

    it "persists #{policy} quota eviction across trace types without touching another partition" do
      allow(Legion::Settings).to receive(:[]).and_call_original
      config = Legion::Extensions::Agentic::Memory.default_settings
      config[:quota].merge!(max_traces: 2, eviction: policy)
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
      scoped = described_class.new(partition_id: 'quota')
      other = described_class.new(partition_id: 'other')
      traces = quota_cases.map.with_index do |(type, confidence), index|
        trace_helper.new_trace(type: type, confidence: confidence, content_payload: { rank: index }, partition_id: 'quota')
                    .merge(last_reinforced: Time.utc(2026, 1, 1) + index)
      end
      traces.each { |trace| scoped.store(trace) }
      foreign = trace_helper.new_trace(type: :semantic, content_payload: { private: 'other' }, partition_id: 'other')
      other.store(foreign)
      Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold].times do
        scoped.record_coactivation(traces[0][:trace_id], traces[2][:trace_id])
        scoped.record_coactivation(traces[1][:trace_id], traces[2][:trace_id])
      end
      scoped.flush
      other.flush
      runner = Object.new.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation)

      expect(runner.enforce_quota(store: scoped)).to include(success: true, within_limits: true)

      evicted = traces[policy == :lru ? 0 : 1][:trace_id]
      survivors = traces.map { |trace| trace[:trace_id] } - [evicted]
      restarted = described_class.new(partition_id: 'quota')
      expect(restarted.all_traces.map { |trace| trace[:trace_id] }).to match_array(survivors)
      expect(restarted.get(traces[2][:trace_id])[:associated_traces]).to match_array(survivors - [traces[2][:trace_id]])
      expect(restarted.retrieve_associated(traces[2][:trace_id]).map { |trace| trace[:trace_id] })
        .to match_array(survivors - [traces[2][:trace_id]])
      expect(described_class.new(partition_id: 'other').get(foreign[:trace_id])[:content_payload]).to eq(private: 'other')
    end

    it "preserves firmware even when it ranks first for #{policy} eviction" do
      scoped = described_class.new(partition_id: 'protected')
      firmware = trace_helper.new_trace(type: :firmware, content_payload: {}, partition_id: 'protected')
      firmware[:last_reinforced] = Time.at(0).utc
      firmware[:confidence] = 0.0
      scoped.store(firmware)
      scoped.store(trace_helper.new_trace(type: :semantic, content_payload: {}, partition_id: 'protected'))

      Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 1, eviction: policy).enforce!(scoped)
      scoped.flush
      expect(described_class.new(partition_id: 'protected').all_traces.map { |trace| trace[:trace_id] }).to eq([firmware[:trace_id]])
    end

    it "uses deterministic #{policy} ordering for missing metadata and explicit fallback values" do
      scoped = described_class.new(partition_id: 'quota-null')
      explicit = trace_helper.new_trace(type: :semantic, content_payload: {}, partition_id: 'quota-null').merge(
        trace_id: '00000000-0000-0000-0000-000000000001', confidence: 0.0, last_reinforced: Time.at(0).utc
      )
      missing = trace_helper.new_trace(type: :episodic, content_payload: {}, partition_id: 'quota-null').merge(
        trace_id: '00000000-0000-0000-0000-000000000002', confidence: nil, last_reinforced: nil
      )
      scoped.store(explicit)
      scoped.store(missing)

      Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 1, eviction: policy).enforce!(scoped)

      expect(scoped.all_traces.map { |trace| trace[:trace_id] }).to eq([missing[:trace_id]])
    end
  end

  it 'keeps trace contents, indexes, and deletion isolated across agent restarts' do
    alice = described_class.new(partition_id: 'alice')
    bob = described_class.new(partition_id: 'bob')
    trace = trace_helper.new_trace(type: :semantic, content_payload: { fact: 'alice' }, partition_id: 'alice')
    alice.store(trace)
    bob.store(trace.merge(content_payload: { fact: 'bob' }, partition_id: 'bob'))
    alice.flush
    bob.flush

    alice = described_class.new(partition_id: 'alice')
    bob = described_class.new(partition_id: 'bob')
    expect(alice.get(trace[:trace_id])[:content_payload]).to eq(fact: 'alice')
    expect(bob.get(trace[:trace_id])[:content_payload]).to eq(fact: 'bob')

    alice.delete(trace[:trace_id])
    alice.flush
    bob.reload
    expect(described_class.new(partition_id: 'alice').all_traces).to eq([])
    expect(bob.get(trace[:trace_id])[:content_payload]).to eq(fact: 'bob')
  end

  it 'does not hydrate ambiguous legacy global cache records' do
    private_trace = trace_helper.new_trace(type: :semantic, content_payload: { fact: 'private' }, partition_id: 'bob')
    legacy_writer = described_class.new(partition_id: 'legacy-fixture')
    legacy_writer.cache_set('legion:memory:trace_index', [private_trace[:trace_id]])
    legacy_writer.cache_set("legion:memory:trace:#{private_trace[:trace_id]}", private_trace)
    legacy_records = cache.dup

    expect(described_class.new(partition_id: 'alice').all_traces).to eq([])
    expect(described_class.new(partition_id: 'bob').all_traces).to eq([])

    store = described_class.new(partition_id: 'alice')
    store.store(private_trace.merge(content_payload: { fact: 'new scoped trace' }, partition_id: 'alice'))
    store.flush
    store.delete(private_trace[:trace_id])
    store.flush

    expect(cache.slice(*legacy_records.keys)).to eq(legacy_records)
  end

  it 'preserves scoped coactivation progress and persisted links without resurrecting deleted links' do
    store = described_class.new(partition_id: 'alice')
    first = trace_helper.new_trace(type: :semantic, content_payload: { fact: 'first' }, partition_id: 'alice')
    second = trace_helper.new_trace(type: :semantic, content_payload: { fact: 'second' }, partition_id: 'alice')
    store.store(first)
    store.store(second)
    store.record_coactivation(first[:trace_id], second[:trace_id])
    store.flush

    restarted = described_class.new(partition_id: 'alice')
    (Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold] - 1).times do
      restarted.record_coactivation(first[:trace_id], second[:trace_id])
    end
    restarted.flush
    restarted.reload

    expect(restarted.retrieve_associated(first[:trace_id]).map { |trace| trace[:trace_id] }).to eq([second[:trace_id]])
    expect(described_class.new(partition_id: 'bob').associations).to eq({})

    restarted.delete(second[:trace_id])
    restarted.flush
    restarted.reload
    expect(restarted.get(second[:trace_id])).to be_nil
    expect(restarted.get(first[:trace_id])[:associated_traces]).to eq([])
    expect(restarted.associations.fetch(first[:trace_id], {})).to eq({})
  end

  describe '#initialize' do
    it 'has logging and cache helpers when loaded directly' do
      allow(Legion::Cache).to receive(:get).and_return(nil)

      store = described_class.new

      expect(store).to respond_to(:log)
      expect(store).to respond_to(:cache_get)
    end
  end

  it 'supports both keyword and existing positional clients without exposing invalid cached rows' do
    rows = {
      'visible' => { trace_id: 'visible', domain_tags: ['public'], trace_type: :semantic, strength: 0.5 },
      'owned'   => { trace_id: 'owned', domain_tags: ['owner:reader'] },
      'foreign' => { trace_id: 'foreign', domain_tags: ['public'], partition_id: 'other' },
      'wrong'   => { trace_id: 'other', domain_tags: ['public'] },
      'invalid' => { trace_id: 'invalid', domain_tags: 'malformed' }
    }
    allow(Legion::Cache).to receive(:get) do |key, **|
      key.end_with?(':index') ? rows.keys : rows[key.split(':').last]
    end

    store = described_class.new
    expect(store.count).to eq(1)
    expect(store.get('visible')).to eq(rows['visible'])
    expect(store.trace(trace_id: 'visible', request: 'extra')).to eq(rows['visible'])
    expect(store.retrieve_by_type(:semantic)).to eq(store.traces_by_domain(domain_tag: 'public'))
    expect(store.write_trace(trace: rows['owned'])).to be_nil
    expect(store.write_trace(trace: rows['foreign'])).to be_nil
    expect(store.write_trace(trace: rows['invalid'])).to be_nil
    store.delete('visible')
    expect(store.count).to eq(0)
  end

  describe '#flush' do
    it 'applies a single retention policy to records, links and their index' do
      policy = Legion::Extensions::Agentic::Memory.default_settings[:trace].merge(cache_ttl: 120, cache_batch_size: 1, coactivation_threshold: 1)
      allow(Legion::Settings).to receive(:[]).and_call_original
      config = Legion::Extensions::Agentic::Memory.default_settings
      config[:trace] = policy
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
      store = described_class.new
      ids = Array.new(2) { store.write_trace(trace: trace_helper.new_trace(type: :semantic, content_payload: {})) }
      store.record_coactivation!(trace_id_a: ids.first, trace_id_b: ids.last)
      store.flush
      expect(Legion::Cache).to have_received(:set).with(anything, anything, ttl: 120, async: false, phi: false).exactly(4).times
      restarted = described_class.new
      expect(restarted.associated_traces(trace_id: ids.first)).to contain_exactly(include(trace_id: ids.last))
    end

    it 'passes cache TTL as a keyword argument' do
      allow(Legion::Cache).to receive(:get).and_return(nil)
      allow(Legion::Cache).to receive(:set).and_return(true)
      store = described_class.new
      trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
        type:            :semantic,
        content_payload: { fact: 'cache flush' }
      )

      store.store(trace)
      store.flush

      expect(Legion::Cache).to have_received(:set).with(
        a_string_including(trace[:trace_id]),
        trace,
        ttl:   86_400,
        async: false,
        phi:   false
      )
    end
  end
end
