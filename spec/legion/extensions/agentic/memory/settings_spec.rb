# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/trace'
require 'legion/extensions/agentic/memory/trace/actors/decay'

RSpec.describe Legion::Extensions::Agentic::Memory::Validation do
  let(:memory) { Legion::Extensions::Agentic::Memory }
  let(:traces) { Legion::Extensions::Agentic::Memory::Trace }
  let(:trace_helper) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }
  let(:decay) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay }
  let(:settings) { memory.default_settings }
  let(:extensions) { { agentic: { memory: settings } } }

  before do
    traces.reset_store!
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(extensions)
  end

  after { traces.reset_store! }

  it 'registers the same defaults for standalone clients and hosted extension initialization' do
    expect(memory.settings).to equal(settings)
    expect(settings[:trace]).to include(coactivation_threshold: 3, tick_interval: 60, max_associations: 20)
    expect(settings[:quota]).to include(interval_seconds: 300, initial_delay_seconds: 15, ranking_page_size: 5000)
    expect(settings[:work_repository]).to eq(max_pending_scan: 8)
    expect(settings[:trace_query]).to eq(type_limit: 100, domain_limit: 100, sql_domain_limit: 50, association_limit: 20,
                                         reinforcement_limit: 10, contact_sample_limit: 32, max_hops: 12, min_strength: 0.1, filter_min_strength: 0.0)
    expect(settings[:snapshot]).to include(enabled: true, auto_restore_on_boot: true, auto_save_on_shutdown: true)
    initial = memory.default_settings
    expect(settings[:trace]).not_to be_frozen
    settings[:trace][:tick_interval] = 120
    expect(memory.settings[:trace][:tick_interval]).to eq(120)
    expect(initial[:trace][:tick_interval]).to eq(60)
  end

  it 'preserves nested false, zero and nil settings alongside sibling defaults across loader replay' do
    loader = Legion::Settings::Loader.new
    loader.settings[:extensions] = { agentic: { memory: { agent_id: 'current', tenant_id: nil, snapshot: { enabled: false, directory: '/current' },
                                                       quota: { initial_delay_seconds: 0, ranking_page_size: 1250 },
                                                       trace_query: { min_strength: 0 } }, sibling: { active: true } } }
    allow(Legion::Settings).to receive(:get).and_return(loader)
    load 'legion/extensions/agentic/memory/settings.rb'
    reloaded = Legion::Settings::Loader.new
    reloaded.load_module_settings(loader.merged_modules)
    expect(reloaded.settings[:extensions][:agentic][:memory]).to eq(memory.default_settings)
    expect(loader.settings[:extensions][:agentic][:sibling]).to eq(active: true)
    current = loader.settings[:extensions][:agentic][:memory]
    expect(current).to include(agent_id: 'current', tenant_id: nil, trace_store: :local)
    expect(current[:snapshot]).to include(enabled: false, directory: '/current', auto_restore_on_boot: true)
    expect(current[:quota]).to include(interval_seconds: 300, initial_delay_seconds: 0, ranking_page_size: 1250)
    expect(current[:trace_query]).to include(min_strength: 0, max_hops: 12)
  end

  it 'ignores old top-level settings even for direct standalone clients' do
    %i[agent memory snapshot gaia].each do |key|
      expect(Legion::Settings).not_to receive(:[]).with(key)
    end
    expect(memory.default_settings).to include(agent_id: 'default', tenant_id: nil, trace_store: :local)
    settings[:agent_id] = 'current'
    expect(trace_helper.new_trace(type: :semantic, content_payload: {})[:partition_id]).to eq('current')
    expect(traces.local_scope(agent_id: nil, identity: 'person').agent_id).to eq('current')
    expect(traces.local_scope(agent_id: 'explicit', identity: 'person').agent_id).to eq('explicit')
    expect(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new.partition_id).to eq('current')
  end

  it 'rebinds unscoped clients when the active partition changes, leaving explicitly supplied stores alone' do
    allow(traces).to receive_messages(local_database: nil, shared_sql_adapter?: false, cache_connected?: false)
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
    expect(pinned.store).to equal(first)
    expect(client.store).to equal(traces.shared_store)
    expect(traces.shared_store.partition_id).to eq('second')
    expect(trace_helper.new_trace(type: :semantic, content_payload: {})[:partition_id]).to eq('second')
  end

  it 'uses the owning extension settings on a nested runner without reading a trace subextension' do
    settings[:trace_query][:domain_limit] = 1
    runner = Legion::Extensions::Agentic::Memory::Trace::Runners::Traces
    2.times { runner.store_trace(type: :semantic, domain_tags: ['one'], content_payload: 'example') }
    expect(runner.retrieve_by_domain(domain_tag: 'one')).to include(count: 1)
    expect(settings[:trace]).not_to have_key(:trace_query)
  end

  it 'keeps the actor and cumulative decay on the same interval' do
    actor = Legion::Extensions::Agentic::Memory::Trace::Actor::Decay.new
    settings[:trace].merge!(tick_interval: 30, emotional_weight: 0.0)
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

  it 'uses separate live cutoffs for queries and reinforcement without filtering maintenance scans' do
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new
    id = client.store_trace(type: :semantic, content_payload: 'kept', domain_tags: ['work'])[:trace_id]
    settings[:trace_query][:filter_min_strength] = 0.6
    expect(client.retrieve_by_type(type: :semantic)[:count]).to eq(0)
    expect(client.retrieve_by_domain(domain_tag: 'work')[:count]).to eq(0)
    expect(client.store.retrieve_by_type(:semantic)).to be_empty
    expect(client.retrieve_by_type(type: :semantic, min_strength: 0)[:count]).to eq(1)
    expect(client.retrieve_and_reinforce(trace_ids: [id])[:count]).to eq(1)
    expect(client.store.all_traces.size).to eq(1)
    settings[:trace_query][:filter_min_strength] = 0
    expect(client.retrieve_by_domain(domain_tag: 'work')[:count]).to eq(1)
  end

  it 'uses trace settings for scoring, reinforcement, pruning and tier boundaries' do
    settings[:trace].merge!(hot_tier_window: 4, warm_tier_window: 8, retrieval_recency_half: 5, association_bonus: 0.2,
                            prune_threshold: 0.1, reinforcement_amount: 0.05, imprint_multiplier: 2)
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
      settings[:trace][:coactivation_threshold] = 1
      settings[:trace_query].merge!(type_limit: 1, domain_limit: 2, association_limit: 1, max_hops: 1, min_strength: 0.6)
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

  it 'rejects a malformed root and invalid lifecycle switches' do
    expect { described_class.lifecycle!(snapshot: settings[:snapshot], pre_compact: { enabled: 'false' }) }.to raise_error(ArgumentError, /pre_compact/)
    extensions[:agentic][:memory] = 'wrong'
    expect { traces.shared_store }.to raise_error(ArgumentError, /memory settings/)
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
        values = input && memory.default_settings[name].merge(input)
        expect { described_class.public_send("#{name}!", name => values) }.to raise_error(ArgumentError, /memory\.#{name}/)
      end
    end
    [{ agent_id: '' }, { tenant_id: [] }, { trace_store: 'other' }].each do |input|
      settings.replace(memory.default_settings.merge(input))
      expect { traces.shared_store }.to raise_error(ArgumentError, /memory/)
    end
    [{ enabled: 'false' }, { directory: '' }, { max_count: 0 }].each do |input|
      settings[:snapshot] = memory.default_settings[:snapshot].merge(input)
      expect { described_class.lifecycle!(snapshot: settings[:snapshot], pre_compact: settings[:pre_compact]) }.to raise_error(ArgumentError, /memory/)
    end
  end
end
