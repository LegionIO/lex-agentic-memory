# frozen_string_literal: true

require 'legion/extensions/agentic/memory/helpers/policy'
require 'legion/extensions/agentic/memory/trace'
require 'legion/extensions/agentic/memory/trace/actors/decay'

RSpec.describe Legion::Extensions::Agentic::Memory::Helpers::Policy do
  let(:memory) { Legion::Extensions::Agentic::Memory }
  let(:traces) { Legion::Extensions::Agentic::Memory::Trace }
  let(:trace_helper) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }
  let(:decay) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay }
  let(:settings) { {} }
  let(:extensions) { { agentic: { memory: settings } } }

  before do
    traces.reset_store!
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(extensions)
  end

  after { traces.reset_store! }

  it 'returns the same defaults before and after extension initialization without changing native settings' do
    expect(described_class.settings).to equal(memory.settings)
    expect(described_class.settings).to equal(settings)
    expect(described_class.trace).to include(coactivation_threshold: 3, tick_interval: 60, max_associations: 20)
    expect(described_class.work_repository).to eq(max_pending_scan: 8)
    expect(described_class.trace_query).to eq(type_limit: 100, domain_limit: 100, sql_domain_limit: 50, association_limit: 20,
                                              reinforcement_limit: 10, max_hops: 12, min_strength: 0.1)
    initial = described_class.values
    expect(settings).to be_empty
    settings.merge!(memory.default_settings)
    expect(described_class.values).to eq(initial)
    expect(settings[:trace]).not_to be_frozen
    settings[:trace][:tick_interval] = 120
    expect(described_class.trace[:tick_interval]).to eq(120)
    expect(initial[:trace][:tick_interval]).to eq(60)
  end

  context 'with a legacy configuration' do
    before do
      allow(Legion::Settings).to receive(:[]).with(:agent).and_return(id: 'old-agent')
      allow(Legion::Settings).to receive(:[]).with(:data).and_return(tenant_id: 'old-tenant', connection: 'excluded')
      allow(Legion::Settings).to receive(:[]).with(:memory).and_return(trace_store: 'shared', pre_compact: { enabled: false })
      allow(Legion::Settings).to receive(:[]).with(:snapshot).and_return(enabled: true, directory: '/old', auto_restore_on_boot: false)
      allow(Legion::Settings).to receive(:[]).with(:gaia).and_return(enabled: true, learning: { enabled: false }, unrelated: 'ignored')
    end

    it 'imports only documented defaults and uses them throughout standalone storage' do
      expect(described_class.storage).to eq(agent_id: 'old-agent', tenant_id: 'old-tenant', trace_store: :shared)
      expect(described_class.lifecycle).to include(pre_compact: { enabled: false }, gaia: { enabled: true, learning: { enabled: false } })
      expect(described_class.lifecycle[:snapshot]).to include(enabled: true, directory: '/old', auto_restore_on_boot: false)
      expect(trace_helper.default_partition_id).to eq('old-agent')
      expect(traces.local_scope(agent_id: nil, identity: 'person').agent_id).to eq('old-agent')
      expect(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new.partition_id).to eq('old-agent')
      expect(settings).to be_empty
    end

    it 'keeps explicit canonical values including false and nil and merges partial nested keys' do
      settings.merge!(agent_id: 'current', tenant_id: nil, trace_store: :local, pre_compact: { enabled: true },
                      snapshot: { enabled: false, directory: '/current' }.freeze)
      expect(described_class.storage).to eq(agent_id: 'current', tenant_id: nil, trace_store: :local)
      expect(described_class.lifecycle).to include(pre_compact: { enabled: true })
      expect(described_class.lifecycle[:snapshot]).to include(enabled: false, directory: '/current', auto_restore_on_boot: false)
      expect(trace_helper.new_trace(type: :semantic, content_payload: {})[:partition_id]).to eq('current')
      expect(traces.local_scope(agent_id: nil, identity: 'person').agent_id).to eq('current')
      expect(traces.local_scope(agent_id: 'explicit', identity: 'person').agent_id).to eq('explicit')
      expect(settings[:snapshot]).to eq(enabled: false, directory: '/current')
    end
  end

  it 'rebinds unscoped clients when the active partition changes, leaving explicitly supplied stores alone' do
    allow(traces).to receive_messages(local_store_available?: false, postgres_available?: false, cache_connected?: false)
    settings[:agent_id] = +'first'
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new
    first = traces.shared_store
    pinned = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: first)
    id = client.store_trace(type: :semantic, content_payload: 'first')[:trace_id]
    client.decay_cycle
    settings[:agent_id].replace('second')
    expect(client.decay_cycle(maintenance: false)).to include(total: 0)
    expect(client.trace(trace_id: id)).to eq(found: false)
    expect(pinned.trace(trace_id: id)).to include(found: true)
    expect(first.partition_id).to eq('first')
    expect(traces.shared_store.partition_id).to eq('second')
    expect(trace_helper.default_partition_id).to eq('second')
  end

  it 'keeps the actor and cumulative decay on the same interval' do
    actor = Legion::Extensions::Agentic::Memory::Trace::Actor::Decay.new
    settings[:trace] = { tick_interval: 30, emotional_weight: 0.0 }
    expect(actor.time).to eq(30)
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new
    started = Time.utc(2026, 1, 10)
    allow(Time).to receive(:now).and_return(started)
    id = client.store_trace(type: :semantic, content_payload: {}, emotional_intensity: 0.9)[:trace_id]
    allow(Time).to receive(:now).and_return(started + 60)
    client.decay_cycle
    expect(client.trace(trace_id: id)[:trace][:strength]).to be_within(1e-12).of(0.5 * (3.0**-0.01))
    settings[:trace][:tick_interval] = 90
    expect(actor.time).to eq(90)
  end

  it 'uses trace settings for scoring, reinforcement, pruning and tier boundaries' do
    settings[:trace] = { hot_tier_window: 4, warm_tier_window: 8, retrieval_recency_half: 5, association_bonus: 0.2,
                         prune_threshold: 0.1, reinforcement_amount: 0.05, imprint_multiplier: 2 }
    now = Time.utc(2026, 1, 10)
    trace = trace_helper.new_trace(type: :semantic, content_payload: {}).merge(last_reinforced: now - 5)
    expect(decay.compute_storage_tier(trace: trace, now: now)).to eq(:warm)
    expect(decay.compute_storage_tier(trace: trace, now: now + 4)).to eq(:cold)
    expect(decay.compute_storage_tier(trace: trace.merge(strength: 0.1), now: now)).to eq(:erased)
    expect(decay.compute_retrieval_score(trace: trace, associated: true, query_time: now)).to be_within(1e-12).of(0.3)
    expect(decay.compute_reinforcement(current_strength: 0.5, imprint_active: true)).to eq(0.6)
  end

  strengths = [0.5, 0.9, 0.3, 0.7].freeze
  [Legion::Extensions::Agentic::Memory::Trace::Helpers::Store,
   Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore].each do |backend|
    it "applies live query defaults to #{backend.name} and its positional readers" do
      allow(Legion::Cache).to receive(:get).and_return(nil)
      settings[:trace] = { coactivation_threshold: 1 }
      settings[:trace_query] = { type_limit: 1, domain_limit: 2, association_limit: 1, max_hops: 1, min_strength: 0.6 }
      store = backend.new
      ids = strengths.map do |strength|
        trace = trace_helper.new_trace(type: :semantic, content_payload: {}, domain_tags: ['work'])
        store.write_trace(trace: trace.merge(strength: strength))
      end
      anchor, strong, weak, distant = ids
      store.record_coactivation!(trace_id_a: anchor, trace_id_b: strong)
      store.record_coactivation!(trace_id_a: anchor, trace_id_b: weak)
      store.record_coactivation!(trace_id_a: strong, trace_id_b: distant)

      expect(store.retrieve_by_type(:semantic)).to contain_exactly(include(trace_id: strong))
      expect(store.traces_by_type(type: :semantic, limit: 3).size).to eq(3)
      expect(store.retrieve_by_domain('work').size).to eq(2)
      expect(store.traces_by_domain(domain_tag: 'work', limit: 1)).to contain_exactly(include(trace_id: strong))
      expect(store.retrieve_associated(anchor, trace_id: weak)).to contain_exactly(include(trace_id: strong))
      expect(store.retrieve_associated(anchor, limit: 2).size).to eq(2)
      expect(store.walk_associations(start_id: anchor)).to contain_exactly(include(trace_id: strong))
      expect(store.walk_associations(start_id: anchor, min_strength: 0).map { |row| row[:trace_id] }).to contain_exactly(strong, weak)
      settings[:trace_query][:max_hops] = 2
      expect(store.walk_associations(start_id: anchor).map { |row| row[:trace_id] }).to contain_exactly(strong, distant)
      expect(store.all_traces.size).to eq(4)
    end
  end

  it 'rejects a malformed root and non-boolean legacy learning flags' do
    allow(Legion::Settings).to receive(:[]).with(:gaia).and_return(learning: { enabled: 'false' })
    expect { described_class.lifecycle }.to raise_error(ArgumentError, /gaia/)
    settings[:gaia] = { learning: { enabled: false } }
    expect(described_class.lifecycle[:gaia]).to eq(learning: { enabled: false })
    extensions[:agentic][:memory] = 'wrong'
    expect { described_class.values }.to raise_error(ArgumentError, /memory settings/)
  end

  it 'rejects malformed or out-of-contract settings before using them' do
    invalid = {
      partner_knowledge: [nil, { direct_threshold: 0.79 }, { support_threshold: Float::NAN }, { support_threshold: 1.01 },
                          { support_count: 1 }, { support_count: 4, max_evidence: 3 }, { max_entries: 49 }, { max_episodes: 25 },
                          { inference_window: 129 }, { max_evidence: 1 }, { recall_limit: 9 }, { recent_limit: '1' },
                          { topic_relevance: 1 }, { cue_relevance: -1 }, { topic_relevance: 0.6, cue_relevance: 0.7 }],
      trace_query:       [nil, { type_limit: -1 }, { domain_limit: nil }, { sql_domain_limit: '5' }, { association_limit: 0 },
                          { reinforcement_limit: 0 }, { max_hops: 0.5 }, { min_strength: Float::NAN }, { min_strength: 1.1 }],
      quota:             [{ max_bytes: 0 }, { max_traces: -1 }, { eviction: 'arbitrary' }],
      batch_decay:       [{ interval_hours: 0 }, { min_confidence: -1 }, { rate: 1.5 }],
      error_tracer:      [{ debounce_window: -1 }, { cleanup_threshold: 0 }],
      work_repository:   [{ max_pending_scan: 0 }, { max_pending_scan: 1.5 }, { max_pending_scan: 9 }],
      trace:             [{ local_batch_size: 401 }, { cache_batch_size: -1 }, { tick_interval: 0 }, { hot_ttl: 0 }, { cache_ttl: nil },
                          { max_associations: 21 }, { coactivation_threshold: 0 }, { hot_tier_window: 20, warm_tier_window: 10 },
                          { reinforcement_amount: -0.1 }, { imprint_multiplier: Float::INFINITY }, { retrieval_recency_half: 0 }]
    }
    invalid.each do |name, options|
      options.each do |input|
        settings.replace(name => input)
        expect { described_class.public_send(name) }.to raise_error(ArgumentError, /memory\.#{name}/)
      end
    end
    [{ agent_id: '' }, { tenant_id: [] }, { trace_store: 'other' }].each do |input|
      settings.replace(input)
      expect { described_class.storage }.to raise_error(ArgumentError, /memory/)
    end
    [{ enabled: 'false' }, { directory: '' }, { max_count: 0 }].each do |input|
      settings.replace(snapshot: input)
      expect { described_class.lifecycle }.to raise_error(ArgumentError, /memory/)
    end
  end
end
