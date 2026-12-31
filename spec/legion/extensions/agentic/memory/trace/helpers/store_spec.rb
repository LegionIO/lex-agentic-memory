# frozen_string_literal: true

require 'sequel'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::Store do
  let(:store) { described_class.new }
  let(:trace_helper) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }

  let(:semantic_trace) { trace_helper.new_trace(type: :semantic, content_payload: { fact: 'ruby is great' }, domain_tags: ['programming']) }
  let(:episodic_trace) { trace_helper.new_trace(type: :episodic, content_payload: { event: 'meeting' }, domain_tags: ['work']) }
  let(:firmware_trace) { trace_helper.new_trace(type: :firmware, content_payload: { directive_text: 'protect' }) }

  it 'limits the in-memory quota to the active partition and preserves unresolved traces' do
    first = store.write_trace(trace: semantic_trace.merge(unresolved: true, last_reinforced: Time.at(0)))
    retained = store.write_trace(trace: episodic_trace)
    foreign = store.write_trace(trace: firmware_trace.merge(partition_id: 'other', trace_type: :semantic))
    quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 2)
    expect(quota.enforce!(store: store)).to eq(0)
    expect(quota.within_limits?(store: store)).to be(true)

    client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { quota: { max_traces: 1 } } } }) do
      expect(client.enforce_quota(scheduled: true)).to include(success: true, evicted: 1, within_limits: true)
    end
    expect(store.trace(trace_id: retained)).to be_nil
    expect(store.all_traces.map { |trace| trace[:trace_id] }).to contain_exactly(first, foreign)
  end

  describe 'legacy storage arguments' do
    it 'accepts implicit trace hashes and ignores unrelated context on positional calls' do
      first = store.store(**semantic_trace)
      second = store.store(episodic_trace, trace_id: 'replace', domain_tags: ['owner:hidden'])
      expect(first).to eq(semantic_trace[:trace_id])
      expect(second).to eq(episodic_trace[:trace_id])
      expect(store.get(first, trace_id: second)).to include(trace_id: first)
      expect(store.retrieve_by_domain('work', domain_tag: 'programming', limit: 1)).to contain_exactly(include(trace_id: second))
      expect(store.retrieve_by_type(:semantic, type: :episodic, limit: 1)).to contain_exactly(include(trace_id: first))
      3.times { store.record_coactivation(first, second, trace_id_a: second) }
      expect(store.retrieve_associated(first, trace_id: second)).to contain_exactly(include(trace_id: second))
      store.delete(second, trace_id: first)
      expect(store.get(first)).not_to be_nil
      expect(store.get(second)).to be_nil
    end

    it 'forwards only the supported domain query options and preserves backend defaults' do
      expect(store).to receive(:traces_by_domain).with(domain_tag: 'work', min_strength: 0.3)
      store.retrieve_by_domain('work', min_strength: 0.3, context: 'extra')
      expect(store).to receive(:restore_traces!).with(traces: [semantic_trace])
      store.restore_traces([semantic_trace], traces: [])
      expect(store.firmware_traces(context: 'extra')).to eq([])
    end
  end

  describe '#store and #get' do
    it 'stores and retrieves a trace' do
      store.store(semantic_trace)
      result = store.get(semantic_trace[:trace_id])
      expect(result[:trace_type]).to eq(:semantic)
    end

    it 'assigns the store partition_id when a trace does not already have one' do
      semantic_trace[:partition_id] = nil

      store.store(semantic_trace)
      result = store.get(semantic_trace[:trace_id])
      expect(result[:partition_id]).to eq('default')
    end

    it 'returns nil for unknown trace_id' do
      expect(store.get('nonexistent')).to be_nil
    end
  end

  describe '#delete' do
    it 'removes a trace' do
      store.store(semantic_trace)
      store.delete(semantic_trace[:trace_id])
      expect(store.get(semantic_trace[:trace_id])).to be_nil
    end
  end

  describe '#retrieve_by_type' do
    it 'returns traces of specified type' do
      store.store(semantic_trace)
      store.store(episodic_trace)

      results = store.retrieve_by_type(:semantic)
      expect(results.size).to eq(1)
      expect(results.first[:trace_type]).to eq(:semantic)
    end

    it 'filters by min_strength' do
      weak_trace = trace_helper.new_trace(type: :semantic, content_payload: {})
      weak_trace[:strength] = 0.1
      store.store(weak_trace)
      store.store(semantic_trace)

      results = store.retrieve_by_type(:semantic, min_strength: 0.4)
      expect(results.size).to eq(1)
    end

    it 'respects limit' do
      3.times { store.store(trace_helper.new_trace(type: :semantic, content_payload: {})) }
      results = store.retrieve_by_type(:semantic, limit: 2)
      expect(results.size).to eq(2)
    end
  end

  describe '#retrieve_by_domain' do
    it 'returns traces matching domain tag' do
      store.store(semantic_trace)
      store.store(episodic_trace)

      results = store.retrieve_by_domain('programming')
      expect(results.size).to eq(1)
    end
  end

  describe '#record_coactivation and #retrieve_associated' do
    it 'links traces after reaching coactivation threshold' do
      store.store(semantic_trace)
      store.store(episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id]) }

      associated = store.retrieve_associated(semantic_trace[:trace_id])
      expect(associated.size).to eq(1)
      expect(associated.first[:trace_id]).to eq(episodic_trace[:trace_id])
    end

    it 'does not link before threshold' do
      store.store(semantic_trace)
      store.store(episodic_trace)

      store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id])

      associated = store.retrieve_associated(semantic_trace[:trace_id])
      expect(associated.size).to eq(0)
    end

    it 'reads associated traces from a stable view without sharing the input array' do
      semantic_trace[:associated_traces] << episodic_trace[:trace_id]
      store.store(semantic_trace)
      store.store(episodic_trace)
      semantic_trace[:associated_traces].clear

      associated = store.retrieve_associated(semantic_trace[:trace_id])
      expect(associated.map { |trace| trace[:trace_id] }).to eq([episodic_trace[:trace_id]])
    end
  end

  describe '#all_traces' do
    it 'returns all stored traces' do
      store.store(semantic_trace)
      store.store(episodic_trace)
      expect(store.all_traces.size).to eq(2)
    end

    it 'filters by min_strength' do
      weak = trace_helper.new_trace(type: :semantic, content_payload: {})
      weak[:strength] = 0.01
      store.store(weak)
      store.store(semantic_trace)

      expect(store.all_traces(min_strength: 0.1).size).to eq(1)
    end
  end

  describe '#parse_db_content' do
    let(:parser) { described_class.allocate }

    it 'returns bracket-prefixed raw log text without logging malformed JSON noise' do
      expect(parser).not_to receive(:log)

      result = parser.send(:parse_db_content, '[tool][file_read] opened file')

      expect(result).to eq('[tool][file_read] opened file')
    end

    it 'still parses JSON object content' do
      result = parser.send(:parse_db_content, '{"event":"meeting"}')

      expect(result).to eq({ event: 'meeting' })
    end

    it 'still parses JSON array content when it looks like serialized payload data' do
      result = parser.send(:parse_db_content, '[{"event":"meeting"}]')

      expect(result).to eq([{ event: 'meeting' }])
    end
  end

  describe '#count' do
    it 'returns number of stored traces' do
      expect(store.count).to eq(0)
      store.store(semantic_trace)
      expect(store.count).to eq(1)
    end
  end

  describe '#firmware_traces' do
    it 'returns only firmware traces' do
      store.store(firmware_trace)
      store.store(semantic_trace)

      results = store.firmware_traces
      expect(results.size).to eq(1)
      expect(results.first[:trace_type]).to eq(:firmware)
    end
  end

  describe '#walk_associations' do
    let(:trace_a) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'a' }) }
    let(:trace_b) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'b' }) }
    let(:trace_c) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'c' }) }
    let(:trace_d) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'd' }) }

    before do
      # Chain: a -> b -> c -> d
      trace_a[:associated_traces] << trace_b[:trace_id]
      trace_b[:associated_traces] << trace_a[:trace_id]
      trace_b[:associated_traces] << trace_c[:trace_id]
      trace_c[:associated_traces] << trace_b[:trace_id]
      trace_c[:associated_traces] << trace_d[:trace_id]
      trace_d[:associated_traces] << trace_c[:trace_id]
      [trace_a, trace_b, trace_c, trace_d].each { |trace| store.store(trace) }
    end

    it 'walks multiple hops from start trace' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids).to include(trace_b[:trace_id], trace_c[:trace_id], trace_d[:trace_id])
    end

    it 'respects max_hops limit' do
      results = store.walk_associations(start_id: trace_a[:trace_id], max_hops: 1)
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids).to include(trace_b[:trace_id])
      expect(found_ids).not_to include(trace_c[:trace_id])
      expect(found_ids).not_to include(trace_d[:trace_id])
    end

    it 'does not include start trace in results' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids).not_to include(trace_a[:trace_id])
    end

    it 'handles cycles without infinite loop' do
      # Add a back-edge from d to a to create a cycle
      trace_d[:associated_traces] << trace_a[:trace_id]
      trace_a[:associated_traces] << trace_d[:trace_id]
      store.store(trace_a)
      store.store(trace_d)
      expect { store.walk_associations(start_id: trace_a[:trace_id]) }.not_to raise_error
      results = store.walk_associations(start_id: trace_a[:trace_id])
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids.uniq.size).to eq(found_ids.size)
    end

    it 'records depth for each discovered trace' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      b_result = results.find { |r| r[:trace_id] == trace_b[:trace_id] }
      c_result = results.find { |r| r[:trace_id] == trace_c[:trace_id] }
      d_result = results.find { |r| r[:trace_id] == trace_d[:trace_id] }
      expect(b_result[:depth]).to eq(1)
      expect(c_result[:depth]).to eq(2)
      expect(d_result[:depth]).to eq(3)
    end

    it 'records the full path to each discovered trace' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      d_result = results.find { |r| r[:trace_id] == trace_d[:trace_id] }
      expect(d_result[:path].first).to eq(trace_a[:trace_id])
      expect(d_result[:path].last).to eq(trace_d[:trace_id])
      expect(d_result[:path].size).to eq(4)
    end

    it 'filters by min_strength and does not traverse beyond filtered nodes' do
      store.write_trace(trace: store.trace(trace_id: trace_b[:trace_id]).merge(strength: 0.05))
      results = store.walk_associations(start_id: trace_a[:trace_id], min_strength: 0.1)
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids).not_to include(trace_b[:trace_id])
      expect(found_ids).not_to include(trace_c[:trace_id])
      expect(found_ids).not_to include(trace_d[:trace_id])
    end

    it 'returns empty array for trace with no associations' do
      lone = trace_helper.new_trace(type: :semantic, content_payload: { label: 'lone' })
      store.store(lone)
      results = store.walk_associations(start_id: lone[:trace_id])
      expect(results).to eq([])
    end

    it 'returns empty array for unknown start_id' do
      results = store.walk_associations(start_id: 'nonexistent-id')
      expect(results).to eq([])
    end
  end

  describe 'local persistence' do
    let(:local_db) do
      d = Sequel.sqlite
      d.create_table(:memory_traces) do
        primary_key :id
        String   :trace_id, size: 36, null: false, unique: true
        String   :trace_type, null: false, default: 'episodic'
        String   :content, text: true, null: false, default: ''
        Float    :strength, default: 1.0
        Float    :peak_strength, default: 1.0
        Float    :base_decay_rate, default: 0.02
        Float    :emotional_valence
        Float    :emotional_intensity, default: 0.0
        String   :domain_tags, text: true
        String   :origin
        String   :source_agent_id
        String   :storage_tier, default: 'hot'
        DateTime :created_at
        DateTime :last_reinforced
        DateTime :last_decayed
        Integer  :reinforcement_count, default: 0
        Float    :confidence, default: 0.5
        String   :partition_id
        String   :associated_traces, text: true
        String   :parent_id
        String   :child_ids, text: true
        TrueClass :unresolved, default: false
        TrueClass :consolidation_candidate, default: false
      end
      d.create_table(:memory_associations) do
        primary_key :id
        String :trace_id_a, size: 36, null: false
        String :trace_id_b, size: 36, null: false
        Integer :coactivation_count, default: 1, null: false
        String :partition_id
        unique %i[trace_id_a trace_id_b]
      end
      d
    end

    before do
      allow(Legion::Data::Local).to receive(:connected?).and_return(true)
      allow(Legion::Data::Local).to receive(:connection).and_return(local_db)
      require 'legion/extensions/agentic/memory/trace/models/trace'
      require 'legion/extensions/agentic/memory/trace/models/association'
    end

    after { local_db.disconnect }

    quota_cases = [[:semantic, 0.9], [:episodic, 0.1], [:procedural, 0.8]].freeze
    %i[lru lowest_confidence].each do |policy|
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

    it 'does not log errors when nil optional columns are deserialized on load' do
      Legion::Data::Model::Local::Memory::Trace.on(database: local_db).insert(
        trace_id:          SecureRandom.uuid,
        trace_type:        'episodic',
        content:           'plain text content',
        partition_id:      'default',
        strength:          1.0,
        domain_tags:       nil,
        associated_traces: nil,
        child_ids:         nil,
        emotional_valence: nil
      )

      fresh = described_class.new
      expect(fresh.count).to eq(1)
      trace = fresh.traces.values.first
      expect(trace[:domain_tags]).to eq([])
      expect(trace[:associated_traces]).to eq([])
      expect(trace[:child_trace_ids]).to eq([])
    end

    it 'does not resurrect deleted association references after a restart' do
      store.store(semantic_trace)
      store.store(episodic_trace)
      Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold].times do
        store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id])
      end
      store.flush

      store.delete(episodic_trace[:trace_id])
      store.flush
      restarted = described_class.new

      expect(restarted.get(episodic_trace[:trace_id])).to be_nil
      expect(restarted.get(semantic_trace[:trace_id])[:associated_traces]).to eq([])
      expect(restarted.retrieve_associated(semantic_trace[:trace_id])).to eq([])
    end
  end

  describe '#restore_traces' do
    it 'replaces existing traces and clears stale associations' do
      store.store(semantic_trace)
      store.store(episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id]) }

      replacement = trace_helper.new_trace(type: :semantic, content_payload: { fact: 'replacement' })
      store.restore_traces([replacement])

      expect(store.count).to eq(1)
      expect(store.get(semantic_trace[:trace_id])).to be_nil
      expect(store.associations).to be_empty
    end
  end
end
