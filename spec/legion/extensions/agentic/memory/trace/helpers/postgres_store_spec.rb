# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'logger'
require 'stringio'
require 'legion/json'
require 'legion/extensions/agentic/memory/trace/shared_sql_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore do
  include_context 'with shared memory SQL'

  let(:tenant_id) { 'test-tenant' }
  let(:store) { described_class.new(tenant_id: tenant_id) }
  let(:trace_helper) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }

  it 'suppresses legacy log payloads from SQL reads before selecting the returned page' do
    id = store.write_trace(trace: episodic_trace)
    rows = Legion::Data::Model::Memory::Trace.where(trace_id: id)
    rows.update(domain_tags: Legion::JSON.dump(%w[error worker]), content: '[Worker] historical failure', unresolved: true, strength: 1.0)
    visible = trace_helper.new_trace(type: :episodic, content_payload: 'operator report', domain_tags: %w[error worker], unresolved: true)
    expect(store.write_trace(trace: visible)).to eq(visible[:trace_id])
    expect(store.trace(trace_id: id)).to be_nil
    expect(store.record_coactivation!(trace_id_a: id, trace_id_b: visible[:trace_id])).to be(false)
    expect(store.update_trace(trace_id: id, fields: { reinforcement_count: 2 })).to be_nil
    expect(store.traces_by_domain(domain_tag: 'error', limit: 1)).to contain_exactly(include(trace_id: visible[:trace_id]))
    expect(store.all_traces).to contain_exactly(include(trace_id: visible[:trace_id]))
    expect(rows.get(:content)).to eq('[Worker] historical failure')
  end

  it 'filters resolved legacy stacks before ranking, scheduled work and explicit decay' do
    id = store.write_trace(trace: episodic_trace)
    rows = Legion::Data::Model::Memory::Trace.where(trace_id: id)
    stack = "RuntimeError: private failure\nworker.rb:7:in run"
    rows.update(domain_tags: Legion::JSON.dump(%w[error unknown]), content: stack, unresolved: false, strength: 1.0)
    issue = episodic_trace.merge(trace_id: 'issue', domain_tags: %w[error unknown], content_payload: 'operator report', strength: 0.8)
    structured = issue.merge(trace_id: 'structured', content_payload: { error: stack }, strength: 0.5)
    [issue, structured].each { |trace| expect(store.write_trace(trace: trace)).to eq(trace[:trace_id]) }
    expect(store.trace(trace_id: id)).to be_nil
    expect(store.traces_by_domain(domain_tag: 'error', limit: 1)).to contain_exactly(include(trace_id: 'issue'))
    expect(store.count).to eq(2)
    expect(store.all_traces.map { |trace| trace[:trace_id] }).to eq(%w[issue structured])
    store.maintenance_slice(kind: :decay, limit: 3) do |records, examined:, **|
      expect(examined).to eq(3)
      expect(records.map { |trace| trace[:trace_id] }).to eq(%w[issue structured])
      true
    end
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
    expect(client.decay_cycle(tick_count: 1)).to include(decayed: 2, total: 2)
    expect(rows.first.values).to include(strength: 1.0, content: stack)
  end

  let(:semantic_trace) do
    trace_helper.new_trace(
      type:            :semantic,
      content_payload: { fact: 'ruby is great' },
      domain_tags:     ['programming']
    )
  end

  let(:episodic_trace) do
    trace_helper.new_trace(
      type:            :episodic,
      content_payload: { event: 'meeting' },
      domain_tags:     ['work']
    )
  end

  let(:firmware_trace) do
    trace_helper.new_trace(
      type:            :firmware,
      content_payload: { directive_text: 'protect' }
    )
  end

  before do
    allow(Legion::Data).to receive(:can_write?).with(:memory_traces).and_return(true)
    allow(Legion::Data).to receive(:can_write?).with(:memory_associations).and_return(true)
    # The host selects SQL by adapter, while readiness uses both named models.
    allow(db).to receive(:adapter_scheme).and_return(:sqlite)
  end

  it 'distinguishes direct SQL domain defaults from runner limits while honoring overrides and ownership' do
    policy = Legion::Extensions::Agentic::Memory.default_settings[:trace_query].merge(domain_limit: 2, sql_domain_limit: 1, type_limit: 1,
                                                                                      association_limit: 1, min_strength: 0.75, max_hops: 1)
    allow(Legion::Settings).to receive(:[]).and_call_original
    config = Legion::Extensions::Agentic::Memory.default_settings
    config[:trace_query] = policy
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
    anchor, strong, weak, hidden = [0.5, 0.8, 0.4, 1.0].each_with_index.map do |strength, index|
      store.write_trace(trace: semantic_trace.merge(trace_id: "entry-#{index}", strength: strength))
    end
    Legion::Data::Model::Memory::Trace.where(trace_id: hidden).update(domain_tags: Legion::JSON.dump(%w[programming owner:hidden]))
    [strong, weak].each { |id| store.record_coactivation!(trace_id_a: anchor, trace_id_b: id) }
    expect(store.retrieve_by_type(:semantic)).to contain_exactly(include(trace_id: strong))
    expect(store.retrieve_by_domain('programming')).to contain_exactly(include(trace_id: strong))
    expect(store.traces_by_domain(domain_tag: 'programming', limit: 3).size).to eq(3)
    expect(client.retrieve_by_domain(domain_tag: 'programming')[:count]).to eq(2)
    expect(client.retrieve_by_domain(domain_tag: 'programming', limit: nil)[:count]).to eq(2)
    expect(store.retrieve_associated(trace_id: anchor)).to contain_exactly(include(trace_id: strong))
    expect(store.associated_traces(trace_id: anchor, limit: nil).size).to eq(2)
    expect(store.walk_associations(start_id: anchor)).to contain_exactly(include(trace_id: strong))
    expect(store.walk_associations(start_id: anchor, min_strength: 0).size).to eq(2)
  end

  it 'writes the same configured agent, tenant and partition through a directly loaded SQL client' do
    allow(Legion::Settings).to receive(:[]).and_call_original
    settings = Legion::Extensions::Agentic::Memory.default_settings.merge(agent_id: 'current', tenant_id: 'current-tenant')
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: settings })
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: described_class.new)
    settings[:agent_id] = 'another'
    result = client.store_trace(type: :semantic, content_payload: 'example')
    expect(Legion::Data::Model::Memory::Trace.where(trace_id: result[:trace_id]).first.values)
      .to include(agent_id: 'current', partition_id: 'current', tenant_id: 'current-tenant')
  end

  quota_cases = [[:semantic, 0.9], [:episodic, 0.1], [:procedural, 0.8]].freeze
  %i[lru lowest_confidence].each do |policy|
    it "enforces #{policy} quotas across types while preserving tenant and agent isolation" do
      scoped = described_class.new(tenant_id: 'quota-tenant', agent_id: 'quota-agent')
      other_agent = described_class.new(tenant_id: 'quota-tenant', agent_id: 'other-agent')
      other_tenant = described_class.new(tenant_id: 'other-tenant', agent_id: 'quota-agent')
      traces = quota_cases.map.with_index do |(type, confidence), index|
        trace_helper.new_trace(type: type, confidence: confidence, content_payload: { rank: index })
                    .merge(last_reinforced: Time.utc(2026, 1, 1) + index)
      end
      traces.each { |trace| scoped.store(trace) }
      foreign_agent = trace_helper.new_trace(type: :sensory, confidence: 0.0, content_payload: { private: 'agent' })
      foreign_tenant = trace_helper.new_trace(type: :sensory, confidence: 0.0, content_payload: { private: 'tenant' })
      other_agent.store(foreign_agent)
      other_tenant.store(foreign_tenant)
      scoped.record_coactivation(traces[0][:trace_id], traces[2][:trace_id])
      scoped.record_coactivation(traces[1][:trace_id], traces[2][:trace_id])
      quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 2, eviction: policy)

      quota.enforce!(scoped)

      evicted = traces[policy == :lru ? 0 : 1][:trace_id]
      survivors = traces.map { |trace| trace[:trace_id] } - [evicted]
      restarted = described_class.new(tenant_id: 'quota-tenant', agent_id: 'quota-agent')
      expect(quota.within_limits?(restarted)).to be true
      expect(restarted.all_traces.map { |trace| trace[:trace_id] }).to match_array(survivors)
      expect(restarted.associations_for(traces[2][:trace_id])).to match_array(survivors - [traces[2][:trace_id]])
      expect(other_agent.retrieve(foreign_agent[:trace_id])[:content_payload]).to eq(private: 'agent')
      expect(other_tenant.retrieve(foreign_tenant[:trace_id])[:content_payload]).to eq(private: 'tenant')
    end

    it "uses deterministic #{policy} ordering for missing metadata and explicit fallback values" do
      scoped = described_class.new(tenant_id: 'quota-null', agent_id: 'quota-null')
      explicit = trace_helper.new_trace(type: :semantic, content_payload: {}).merge(
        trace_id: '00000000-0000-0000-0000-000000000001', confidence: 0.0, last_reinforced: Time.at(0).utc
      )
      missing = trace_helper.new_trace(type: :episodic, content_payload: {}).merge(
        trace_id: '00000000-0000-0000-0000-000000000002', confidence: nil, last_reinforced: nil
      )
      scoped.store(explicit)
      scoped.store(missing)

      Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 1, eviction: policy).enforce!(scoped)

      expect(scoped.all_traces.map { |trace| trace[:trace_id] }).to eq([missing[:trace_id]])
    end
  end

  # --- db_ready? ---

  describe '#db_ready?' do
    it 'fails closed if the active connection differs from the bound models' do
      other = Sequel.sqlite
      allow(Legion::Data::Connection).to receive(:sequel).and_return(other)
      expect(store.db_ready?).to be(false)
    ensure
      other&.disconnect
    end

    it 'returns true when Legion::Data is connected and both tables exist' do
      expect(store.db_ready?).to be true
    end

    it 'returns false when memory_traces does not exist' do
      db.drop_table(:memory_traces)
      expect(store.db_ready?).to be false
    end

    it 'returns false when memory_associations does not exist' do
      db.drop_table(:memory_associations)
      expect(store.db_ready?).to be false
    end

    it 'returns false when the database connection raises a storage error' do
      allow(Legion::Data::Connection).to receive(:sequel).and_raise(Sequel::DatabaseConnectionError, 'no db')
      expect(store.db_ready?).to be false
    end

    it 'surfaces a programming error from the database provider' do
      allow(Legion::Data::Connection).to receive(:sequel).and_raise(ArgumentError, 'incorrect call')
      expect { store.db_ready? }.to raise_error(ArgumentError, 'incorrect call')
    end

    it 'returns false when user lacks INSERT privilege on memory_traces' do
      allow(Legion::Data).to receive(:can_write?).with(:memory_traces).and_return(false)
      expect(store.db_ready?).to be false
    end

    it 'returns true when user has INSERT privilege on memory_traces' do
      allow(Legion::Data).to receive(:can_write?).with(:memory_traces).and_return(true)
      expect(store.db_ready?).to be true
    end

    it 'returns false when user lacks INSERT privilege on memory_associations' do
      allow(Legion::Data).to receive(:can_write?).with(:memory_associations).and_return(false)
      expect(store.db_ready?).to be false
    end

    it 'returns true when user has INSERT privilege on both tables' do
      allow(Legion::Data).to receive(:can_write?).with(:memory_traces).and_return(true)
      allow(Legion::Data).to receive(:can_write?).with(:memory_associations).and_return(true)
      expect(store.db_ready?).to be true
    end
  end

  # --- store insert_conflict syntax ---

  describe '#store insert_conflict syntax' do
    it 'calls insert_conflict with target: :trace_id (not :replace symbol)' do
      output = StringIO.new
      db.loggers << Logger.new(output)
      expect(store.store(semantic_trace)).to eq(semantic_trace[:trace_id])
      expect(output.string).to match(/ON CONFLICT \([\x60"]trace_id[\x60"]\) DO NOTHING/i)
    end
  end

  # --- store agent_id population ---

  describe '#store agent_id population' do
    it 'writes agent_id to the database row' do
      store.store(semantic_trace)
      row = Legion::Data::Model::Memory::Trace.where(trace_id: semantic_trace[:trace_id]).first
      expect(row[:agent_id]).not_to be_nil
    end

    it 'uses the resolved agent_id from settings' do
      custom_store = described_class.new(tenant_id: tenant_id, agent_id: 'my-agent')
      custom_store.store(semantic_trace)
      row = Legion::Data::Model::Memory::Trace.where(trace_id: semantic_trace[:trace_id]).first
      expect(row[:agent_id]).to eq('my-agent')
    end
  end

  # --- store + retrieve ---

  describe '#store and #retrieve' do
    it 'stores a trace and retrieves it by trace_id' do
      store.store(semantic_trace)
      result = store.retrieve(semantic_trace[:trace_id])
      expect(result).not_to be_nil
      expect(result[:trace_type]).to eq(:semantic)
      expect(result[:trace_id]).to eq(semantic_trace[:trace_id])
    end

    it 'returns nil for an unknown trace_id' do
      expect(store.retrieve('nonexistent-uuid')).to be_nil
    end

    it 'returns the trace_id on success' do
      tid = store.store(semantic_trace)
      expect(tid).to eq(semantic_trace[:trace_id])
    end

    it 'upserts on duplicate trace_id (second store overwrites)' do
      store.store(semantic_trace)
      updated = semantic_trace.merge(strength: 0.99)
      store.store(updated)
      result = store.retrieve(semantic_trace[:trace_id])
      expect(result[:strength]).to be_within(0.001).of(0.99)
    end

    it 'scopes retrieve to the correct tenant' do
      store.store(semantic_trace)
      other_store = described_class.new(tenant_id: 'other-tenant')
      expect(other_store.retrieve(semantic_trace[:trace_id])).to be_nil
    end

    it 'scopes retrieve to the correct agent within the same tenant' do
      store.store(semantic_trace)
      other_store = described_class.new(tenant_id: tenant_id, agent_id: 'other-agent')
      expect(other_store.retrieve(semantic_trace[:trace_id])).to be_nil
    end

    it 'returns nil when db not ready' do
      db.drop_table(:memory_traces)
      expect(store.retrieve(semantic_trace[:trace_id])).to be_nil
    end
  end

  # --- null byte sanitization ---

  describe 'null byte sanitization' do
    it 'strips null bytes from string content and stores successfully' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: "hello\x00world")
      result = store.store(trace)
      expect(result).not_to be_nil

      retrieved = store.retrieve(trace[:trace_id])
      expect(retrieved[:content_payload]).to eq('helloworld')
    end

    it 'strips null bytes from hash content payloads' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: { text: "has\x00null" })
      result = store.store(trace)
      expect(result).not_to be_nil

      row = Legion::Data::Model::Memory::Trace.where(trace_id: trace[:trace_id]).first
      expect(row[:content]).not_to include("\x00")
    end

    it 'strips null bytes from domain_tags' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: 'clean', domain_tags: ["tag\x00bad"])
      store.store(trace)

      row = Legion::Data::Model::Memory::Trace.where(trace_id: trace[:trace_id]).first
      expect(row[:domain_tags]).not_to include("\x00")
    end

    it 'stores cleanly when no null bytes are present' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: 'no nulls here')
      result = store.store(trace)
      expect(result).not_to be_nil

      retrieved = store.retrieve(trace[:trace_id])
      expect(retrieved[:content_payload]).to eq('no nulls here')
    end

    it 'strips null bytes during partial update' do
      store.store(semantic_trace)
      store.update(semantic_trace[:trace_id], content_payload: { text: "up\x00dated" })

      row = Legion::Data::Model::Memory::Trace.where(trace_id: semantic_trace[:trace_id]).first
      expect(row[:content]).not_to include("\x00")
    end
  end

  describe 'emotional valence normalization' do
    it 'normalizes string-backed affect fields before persisting' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: { event: 'partner ping' })
      trace[:emotional_valence] = '0.7'
      trace[:emotional_intensity] = '0.9'

      store.store(trace)

      row = Legion::Data::Model::Memory::Trace.where(trace_id: trace[:trace_id]).first
      expect(row[:emotional_valence]).to be_within(0.001).of(0.7)
      expect(row[:emotional_intensity]).to be_within(0.001).of(0.9)
    end
  end

  # --- retrieve_by_type ---

  describe '#retrieve_by_type' do
    before do
      store.store(semantic_trace)
      store.store(episodic_trace)
    end

    it 'returns only traces of the requested type' do
      results = store.retrieve_by_type(:semantic)
      expect(results.size).to eq(1)
      expect(results.first[:trace_type]).to eq(:semantic)
    end

    it 'filters by min_strength' do
      weak = trace_helper.new_trace(type: :semantic, content_payload: {})
      weak[:strength] = 0.1
      store.store(weak)

      results = store.retrieve_by_type(:semantic, min_strength: 0.4)
      expect(results.size).to eq(1)
    end

    it 'respects limit' do
      3.times { store.store(trace_helper.new_trace(type: :semantic, content_payload: {})) }
      results = store.retrieve_by_type(:semantic, limit: 2)
      expect(results.size).to eq(2)
    end

    it 'returns empty array when db not ready' do
      db.drop_table(:memory_traces)
      expect(store.retrieve_by_type(:semantic)).to eq([])
    end
  end

  # --- retrieve_by_domain ---

  describe '#retrieve_by_domain' do
    it 'returns traces whose domain_tags include the given tag' do
      store.store(semantic_trace)
      store.store(episodic_trace)

      results = store.retrieve_by_domain('programming')
      expect(results.size).to eq(1)
      expect(results.first[:trace_type]).to eq(:semantic)
    end

    it 'returns empty when no matches' do
      store.store(semantic_trace)
      expect(store.retrieve_by_domain('unknown_tag')).to eq([])
    end
  end

  # --- all_traces ---

  describe '#all_traces' do
    it 'returns all traces for the tenant' do
      store.store(semantic_trace)
      store.store(episodic_trace)
      expect(store.all_traces.size).to eq(2)
    end

    it 'does not include traces from another tenant' do
      store.store(semantic_trace)
      other = described_class.new(tenant_id: 'other')
      other.store(episodic_trace)
      expect(store.all_traces.size).to eq(1)
    end

    it 'does not include traces from another agent in the same tenant' do
      store.store(semantic_trace)
      other = described_class.new(tenant_id: tenant_id, agent_id: 'other-agent')
      other.store(episodic_trace)
      expect(store.all_traces.map { |trace| trace[:trace_id] }).to eq([semantic_trace[:trace_id]])
    end

    it 'returns empty array when db not ready' do
      db.drop_table(:memory_traces)
      expect(store.all_traces).to eq([])
    end
  end

  describe 'authoritative ownership' do
    let(:hot_tier) { Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier }
    let(:id) { semantic_trace[:trace_id] }

    it 'never treats a missing ID as an instruction to access an unkeyed persistent row' do
      Legion::Data::Model::Memory::Trace.insert(
        tenant_id: tenant_id, agent_id: 'default', trace_type: 'semantic', content: 'legacy', trace_id: nil
      )
      expect(store.write_trace(trace: semantic_trace.merge(trace_id: nil))).to be_nil
      expect(store.trace(trace_id: nil)).to be_nil
      expect(store.update_trace(trace_id: nil, fields: { content: 'replacement' })).to be_nil
      expect(store.delete_trace(trace_id: nil)).to be_nil
      expect(store.all_traces).to be_empty
      expect(Legion::Data::Model::Memory::Trace.select_map(:content)).to eq(['legacy'])
    end

    it 'does not consult cache for missing, malformed, private or foreign records' do
      store.write_trace(trace: semantic_trace)
      allow(hot_tier).to receive(:available?).and_return(true)
      expect(hot_tier).not_to receive(:fetch_trace)
      expect(hot_tier).not_to receive(:cache_trace)

      foreign = described_class.new(tenant_id: 'other')
      expect(foreign.trace(trace_id: id)).to be_nil
      expect(store.trace(trace_id: 'missing')).to be_nil
      ['invalid', '{}', '[null]', Legion::JSON.dump(['partner:other'])].each do |tags|
        Legion::Data::Model::Memory::Trace.where(trace_id: id).update(domain_tags: tags)
        expect(store.trace(trace_id: id)).to be_nil
        expect(store.write_trace(trace: semantic_trace)).to be_nil
        expect(store.update_trace(trace_id: id, fields: { strength: 0.2 })).to be_nil
        expect(store.delete_trace(trace_id: id)).to be_nil
      end
      expect(Legion::Data::Model::Memory::Trace.where(trace_id: id).count).to eq(1)
    end

    it 'discards a stale payload whose cached owner tags decoded to an empty list' do
      store.write_trace(trace: semantic_trace)
      current = store.trace(trace_id: id)
      stale = current.merge(content_payload: { private: true }, domain_tags: [])
      allow(hot_tier).to receive(:available?).and_return(true)
      allow(hot_tier).to receive(:fetch_trace).and_return(stale)
      expect(hot_tier).to receive(:cache_trace).with(current, tenant_id: tenant_id, agent_id: 'default')
      expect(store.trace(trace_id: id)).to eq(current)
    end

    it 'does not issue a receipt when the public write was rejected' do
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
      allow(store).to receive(:write_trace).and_return(nil)
      result = client.store_trace(type: :semantic, content_payload: {})
      expect(result).to include(success: false, stored: false, reason: :persistence_failed)
      expect(result).not_to have_key(:trace_id)
    end

    it 'does not claim a successful deletion or reinforcement after a rejected write' do
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
      id = client.store_trace(type: :semantic, content_payload: {})[:trace_id]
      allow(store).to receive(:delete_trace).and_return(nil)
      allow(store).to receive(:write_trace).and_return(nil)
      expect(client.delete_trace(trace_id: id)).to include(success: false, deleted: false, reason: :persistence_failed)
      expect(client.reinforce(trace_id: id)).to include(success: false, reinforced: false, reason: :persistence_failed)
      expect(client.trace(trace_id: id)[:trace][:reinforcement_count]).to eq(0)
    end

    it 'disallows moving a public trace through a conflicting ID or a partial update' do
      store.write_trace(trace: semantic_trace)
      original = Legion::Data::Model::Memory::Trace.where(trace_id: id).first
      [described_class.new(tenant_id: 'other'), described_class.new(tenant_id: tenant_id, agent_id: 'other')].each do |foreign|
        expect(foreign.write_trace(trace: semantic_trace.merge(content_payload: 'replacement'))).to be_nil
        expect(foreign.update_trace(trace_id: id, fields: { strength: 1.0 })).to be_nil
        expect(foreign.delete_trace(trace_id: id)).to be_nil
      end
      expect(store.write_trace(trace: semantic_trace.merge(partition_id: 'other'))).to be_nil
      %i[tenant_id agent_id partition_id trace_id id metadata].each do |key|
        expect(store.update_trace(trace_id: id, fields: { key => 'other', strength: 1.0 })).to be_nil
        expect(store.update_trace(trace_id: id, fields: { key.to_s => 'other', strength: 1.0 })).to be_nil
      end
      expect(store.update_trace(trace_id: id, fields: { domain_tags: ['owner:other'] })).to be_nil
      expect(Legion::Data::Model::Memory::Trace.where(trace_id: id).first).to eq(original)
    end
  end

  describe '#associated_traces' do
    let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store) }

    it 'uses both link directions, filters before limiting and keeps other owners and tenants out' do
      anchor = store.write_trace(trace: semantic_trace, context: 'extra')
      strong = store.write_trace(trace: episodic_trace.merge(strength: 0.8))
      weak = store.write_trace(trace: firmware_trace.merge(strength: 0.25))
      private_id = store.write_trace(trace: episodic_trace.merge(trace_id: 'private', strength: 1.0))
      Legion::Data::Model::Memory::Trace.where(trace_id: private_id).update(domain_tags: Legion::JSON.dump(['owner:other']))
      foreign = described_class.new(tenant_id: 'separate').write_trace(trace: semantic_trace.merge(trace_id: 'foreign', strength: 1.0))
      another = described_class.new(tenant_id: tenant_id, agent_id: 'other').write_trace(trace: semantic_trace.merge(trace_id: 'other'))
      stale = store.write_trace(trace: episodic_trace.merge(trace_id: 'stale', strength: 0.95))

      [weak, private_id, foreign, another].each { |id| store.record_coactivation!(trace_id_a: anchor, trace_id_b: id) }
      store.record_coactivation!(trace_id_a: strong, trace_id_b: anchor)
      Legion::Data::Model::Memory::Association.insert(trace_id_a: stale, trace_id_b: anchor, tenant_id: 'separate')

      expect(client.retrieve_associated(trace_id: anchor)[:traces].map { |trace| trace[:trace_id] }).to eq([strong, weak])
      expect(client.retrieve_associated(trace_id: anchor, limit: 1)).to include(count: 1, traces: [include(trace_id: strong)])
      expect(client.retrieve_associated(trace_id: anchor, min_strength: 0.5)).to include(count: 1, traces: [include(trace_id: strong)])
      expect(store.associated_traces(trace_id: anchor, limit: 0)).to eq([])
      expect(store.associated_traces(trace_id: private_id)).to eq([])
      expect(store.associated_traces(trace_id: foreign)).to eq([])
      expect(store.associated_traces(trace_id: 'absent')).to eq([])
      expect(store.walk_associations(start_id: anchor).map { |row| row[:trace_id] }).to contain_exactly(strong, weak)
    end

    it 'keeps legacy lookup calls working without giving private rows a result slot' do
      id = store.write_trace(trace: semantic_trace)
      legacy_id = store.store(semantic_trace.merge(trace_id: 'legacy', strength: 1.0))
      Legion::Data::Model::Memory::Trace.where(trace_id: legacy_id).update(domain_tags: Legion::JSON.dump(%w[programming partner:legacy]))

      expect(store.get(legacy_id)).to be_nil
      expect(store.trace(trace_id: legacy_id)).to be_nil
      expect(store.retrieve_by_domain('programming', limit: 1)).to contain_exactly(include(trace_id: id))
      expect(store.traces_by_type(type: :semantic, limit: 1)).to contain_exactly(include(trace_id: id))
      expect(store.all_traces).to contain_exactly(include(trace_id: id))
      expect(store.delete_trace(trace_id: legacy_id)).to be_nil
      expect(Legion::Data::Model::Memory::Trace.where(trace_id: legacy_id).count).to eq(1)
    end
  end

  it 'uses the published metadata column when the optional child ID column is absent' do
    db.alter_table(:memory_traces) do
      drop_column :child_trace_ids
      add_column :metadata, String, text: true
    end
    Legion::Data::Model::Memory::Trace.set_dataset(Legion::Data::Model::Memory::Trace.dataset)
    id = store.write_trace(trace: semantic_trace.merge(child_trace_ids: ['first']))
    expect(store.trace(trace_id: id)).to include(child_trace_ids: ['first'])
    Legion::Data::Model::Memory::Trace.where(trace_id: id).update(metadata: Legion::JSON.dump({ auxiliary: 'preserved', child_trace_ids: ['first'] }))
    store.update_trace(trace_id: id, fields: { child_trace_ids: ['second'] })
    expect(store.trace(trace_id: id)).to include(child_trace_ids: ['second'])
    metadata = Legion::JSON.load(Legion::Data::Model::Memory::Trace.where(trace_id: id).get(:metadata))
    expect(metadata).to eq(auxiliary: 'preserved', child_trace_ids: ['second'])
  end

  # --- delete ---

  describe '#delete' do
    it 'removes the trace so it can no longer be retrieved' do
      store.store(semantic_trace)
      store.delete(semantic_trace[:trace_id])
      expect(store.retrieve(semantic_trace[:trace_id])).to be_nil
    end

    it 'removes association rows for the deleted trace' do
      store.store(semantic_trace)
      store.store(episodic_trace)
      store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id])
      store.delete(semantic_trace[:trace_id])

      expect(Legion::Data::Model::Memory::Association.where(trace_id_a: semantic_trace[:trace_id]).count).to eq(0)
      expect(Legion::Data::Model::Memory::Association.where(trace_id_b: semantic_trace[:trace_id]).count).to eq(0)
    end

    it 'does not raise when the trace does not exist' do
      expect { store.delete('ghost-uuid') }.not_to raise_error
    end
  end

  # --- update ---

  describe '#update' do
    it 'modifies fields in place' do
      store.store(semantic_trace)
      store.update(semantic_trace[:trace_id], strength: 0.77)
      result = store.retrieve(semantic_trace[:trace_id])
      expect(result[:strength]).to be_within(0.001).of(0.77)
    end

    it 'translates content_payload to the content column' do
      store.store(semantic_trace)
      store.update(semantic_trace[:trace_id], content_payload: { updated: true })
      row = Legion::Data::Model::Memory::Trace.where(trace_id: semantic_trace[:trace_id]).first
      expect(row[:content]).to include('updated')
    end

    it 'does not raise when db not ready' do
      db.drop_table(:memory_traces)
      expect { store.update('any', strength: 0.5) }.not_to raise_error
    end
  end

  # --- record_coactivation ---

  describe '#record_coactivation' do
    before do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)
    end

    it 'rejects invalid endpoints through both direct protocols and never increments stale links' do
      anchor = semantic_trace[:trace_id]
      neighbor = episodic_trace[:trace_id]
      foreign = described_class.new(tenant_id: 'separate').write_trace(trace: semantic_trace.merge(trace_id: 'foreign'))
      other = described_class.new(tenant_id: tenant_id, agent_id: 'other').write_trace(trace: semantic_trace.merge(trace_id: 'other'))
      expect(store.record_coactivation(anchor, neighbor, context: 'extra')).to be(true)
      Legion::Data::Model::Memory::Trace.where(trace_id: neighbor).update(domain_tags: Legion::JSON.dump(['partner:private']))
      invalid = store.write_trace(trace: episodic_trace.merge(trace_id: 'bad-tags'))
      Legion::Data::Model::Memory::Trace.where(trace_id: invalid).update(domain_tags: '{}')

      [nil, 'missing', neighbor, foreign, other, invalid].each do |id|
        expect(store.record_coactivation!(trace_id_a: anchor, trace_id_b: id)).to be(false)
        expect(store.record_coactivation(id, anchor)).to be(false)
      end
      expect(Legion::Data::Model::Memory::Association.count).to eq(1)
      expect(Legion::Data::Model::Memory::Association.first.values).to include(coactivation_count: 1, tenant_id: tenant_id)
      expect(store.associations_for(anchor)).to be_empty
      expect(store.associations_for(neighbor)).to be_empty
    end

    it 'leaves an existing foreign-tenant edge unchanged even when both endpoints are locally visible' do
      a = semantic_trace[:trace_id]
      b = episodic_trace[:trace_id]
      Legion::Data::Model::Memory::Association.insert(trace_id_a: a, trace_id_b: b, tenant_id: 'foreign', coactivation_count: 7)
      expect(store.record_coactivation(a, b)).to be(false)
      expect(store.associations_for(a)).to be_empty
      expect(Legion::Data::Model::Memory::Association.first.values).to include(coactivation_count: 7, tenant_id: 'foreign')
    end

    it 'does not claim a successful runner link if the database rejects it' do
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
      db.run("CREATE TRIGGER reject_link BEFORE INSERT ON memory_associations BEGIN SELECT RAISE(ABORT, 'blocked'); END")
      result = client.hebbian_link(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id])
      expect(result).to include(success: false, linked: false)
      expect(Legion::Data::Model::Memory::Association.count).to eq(0)
    end

    it 'creates an association row' do
      store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id])
      row = Legion::Data::Model::Memory::Association.where(
        trace_id_a: semantic_trace[:trace_id],
        trace_id_b: episodic_trace[:trace_id]
      ).first
      expect(row).not_to be_nil
      expect(row[:coactivation_count]).to eq(1)
    end

    it 'increments coactivation_count on repeated calls' do
      2.times { store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id]) }
      row = Legion::Data::Model::Memory::Association.where(
        trace_id_a: semantic_trace[:trace_id],
        trace_id_b: episodic_trace[:trace_id]
      ).first
      expect(row[:coactivation_count]).to eq(2)
    end

    it 'does nothing when both IDs are the same' do
      store.record_coactivation(semantic_trace[:trace_id], semantic_trace[:trace_id])
      expect(Legion::Data::Model::Memory::Association.count).to eq(0)
    end
  end

  # --- associations_for ---

  describe '#associations_for' do
    before do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)
    end

    it 'returns neighbor trace IDs (bidirectional)' do
      store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id])
      neighbors = store.associations_for(semantic_trace[:trace_id])
      expect(neighbors).to include(episodic_trace[:trace_id])
    end

    it 'finds associations from the b-side as well' do
      store.record_coactivation(semantic_trace[:trace_id], episodic_trace[:trace_id])
      neighbors = store.associations_for(episodic_trace[:trace_id])
      expect(neighbors).to include(semantic_trace[:trace_id])
    end

    it 'returns empty array when no associations exist' do
      expect(store.associations_for('no-assoc-id')).to eq([])
    end
  end

  # --- walk_associations ---

  describe '#walk_associations' do
    let(:trace_a) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'a' }) }
    let(:trace_b) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'b' }) }
    let(:trace_c) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'c' }) }
    let(:trace_d) { trace_helper.new_trace(type: :semantic, content_payload: { label: 'd' }) }

    before do
      [trace_a, trace_b, trace_c, trace_d].each { |t| store.store(t) }
      # Chain: a -> b -> c -> d
      store.record_coactivation(trace_a[:trace_id], trace_b[:trace_id])
      store.record_coactivation(trace_b[:trace_id], trace_c[:trace_id])
      store.record_coactivation(trace_c[:trace_id], trace_d[:trace_id])
    end

    it 'traverses multiple hops and returns all reachable traces' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids).to include(trace_b[:trace_id], trace_c[:trace_id], trace_d[:trace_id])
    end

    it 'respects max_hops' do
      results = store.walk_associations(start_id: trace_a[:trace_id], max_hops: 1)
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids).to include(trace_b[:trace_id])
      expect(found_ids).not_to include(trace_c[:trace_id])
    end

    it 'does not include the start trace in results' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      expect(results.map { |r| r[:trace_id] }).not_to include(trace_a[:trace_id])
    end

    it 'records depth for each discovered trace' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      b_result = results.find { |r| r[:trace_id] == trace_b[:trace_id] }
      c_result = results.find { |r| r[:trace_id] == trace_c[:trace_id] }
      expect(b_result[:depth]).to eq(1)
      expect(c_result[:depth]).to eq(2)
    end

    it 'records the full traversal path' do
      results = store.walk_associations(start_id: trace_a[:trace_id])
      d_result = results.find { |r| r[:trace_id] == trace_d[:trace_id] }
      expect(d_result[:path].first).to eq(trace_a[:trace_id])
      expect(d_result[:path].last).to eq(trace_d[:trace_id])
    end

    it 'handles cycles without looping infinitely' do
      store.record_coactivation(trace_d[:trace_id], trace_a[:trace_id])
      expect { store.walk_associations(start_id: trace_a[:trace_id]) }.not_to raise_error
      results = store.walk_associations(start_id: trace_a[:trace_id])
      ids = results.map { |r| r[:trace_id] }
      expect(ids.uniq.size).to eq(ids.size)
    end

    it 'returns empty array for an unknown start_id' do
      expect(store.walk_associations(start_id: 'ghost')).to eq([])
    end

    it 'filters neighbors below min_strength' do
      Legion::Data::Model::Memory::Trace.where(trace_id: trace_b[:trace_id]).update(strength: 0.01)
      results = store.walk_associations(start_id: trace_a[:trace_id], min_strength: 0.1)
      found_ids = results.map { |r| r[:trace_id] }
      expect(found_ids).not_to include(trace_b[:trace_id])
      expect(found_ids).not_to include(trace_c[:trace_id])
    end
  end

  describe 'shared quota' do
    let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store) }
    let(:policy) { :lru }
    let(:older) { semantic_trace.merge(trace_id: 'older', confidence: 0.9, last_reinforced: Time.utc(2025, 4, 1)) }
    let(:lower) { episodic_trace.merge(trace_id: 'lower', confidence: 0.2, last_reinforced: Time.utc(2025, 4, 2)) }

    before do
      quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 2, eviction: policy)
      allow(Legion::Extensions::Agentic::Memory::Trace::Quota).to receive(:new).and_return(quota)
      earlier = semantic_trace.merge(confidence: 0.1, last_reinforced: Time.utc(2025, 3, 1))
      [older, lower, earlier.merge(trace_id: 'private'), earlier.merge(trace_id: 'invalid'),
       firmware_trace.merge(trace_id: 'pinned', confidence: 0.0, last_reinforced: Time.utc(2025, 1, 1))].each do |trace|
        store.write_trace(trace: trace)
      end
      Legion::Data::Model::Memory::Trace.where(trace_id: 'private').update(domain_tags: Legion::JSON.dump(['owner:hidden']))
      Legion::Data::Model::Memory::Trace.where(trace_id: 'invalid').update(domain_tags: '{}')
      described_class.new(tenant_id: 'foreign').write_trace(trace: earlier.merge(trace_id: 'tenant'))
      described_class.new(tenant_id: tenant_id, agent_id: 'other').write_trace(trace: earlier.merge(trace_id: 'other'))
    end

    it 'bounds scheduled SQL eviction and preserves hidden, protected and foreign records' do
      store.write_trace(trace: semantic_trace.merge(trace_id: 'newest', last_reinforced: Time.utc(2026, 1, 1)))
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { trace: { local_batch_size: 1 } } } }) do
        expect(client.enforce_quota(scheduled: true)).to include(success: true, evicted: 1, within_limits: false)
        expect(client.enforce_quota(scheduled: true)).to include(success: true, evicted: 1, within_limits: true)
      end
      expect(Legion::Data::Model::Memory::Trace.select_map(:trace_id)).to contain_exactly('pinned', 'newest', 'private', 'invalid', 'tenant', 'other')
    end

    it 'does not report compliance when the shared database is unavailable' do
      allow(store).to receive(:db_ready?).and_return(false)
      expect(client.enforce_quota(scheduled: true)).to include(success: false, reason: :persistence_failed, within_limits: false)
    end

    it 'retains unresolved rows under both policies while allowing explicit erasure' do
      store.update_trace(trace_id: 'older', fields: { unresolved: true })
      store.update_trace(trace_id: 'lower', fields: { unresolved: true })
      expect(client.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked, within_limits: false, evicted: 0)
      expect(store.delete_lowest_confidence(count: 2)).to be_empty
      expect(store.count).to eq(3)
      expect(store.delete_trace(trace_id: 'older')).to eq(1)
      expect(client.enforce_quota).to include(success: true, within_limits: true, evicted: 0)
    end

    it 'applies a single limit to public traces and evicts only the least recently used eligible trace' do
      expect(store.count).to eq(3)
      expect(client.enforce_quota).to include(success: true, within_limits: true)
      expect(store.count).to eq(2)
      expect(Legion::Data::Model::Memory::Trace.select_map(:trace_id)).to contain_exactly('pinned', 'lower', 'private', 'invalid', 'tenant', 'other')
      expect(client.enforce_quota).to include(within_limits: true)
      expect(store.firmware_traces(request: 'context').map { |row| row[:trace_id] }).to eq(['pinned'])
    end

    context 'with lowest confidence eviction' do
      let(:policy) { :lowest_confidence }

      it 'skips ineligible records before applying the eviction count and respects explicit type filters' do
        expect(store.delete_lowest_confidence(trace_type: :semantic, count: 0)).to be_empty
        expect(store.delete_lowest_confidence(trace_type: :firmware, count: 1)).to be_empty
        expect(client.enforce_quota).to include(within_limits: true)
        expect(Legion::Data::Model::Memory::Trace.select_map(:trace_id)).to contain_exactly('pinned', 'older', 'private', 'invalid', 'tenant', 'other')
        expect(store.delete_lowest_confidence(trace_type: :episodic, count: 2)).to be_empty
        expect(store.delete_lowest_confidence(trace_type: :semantic, count: 2)).to eq(['older'])
      end
    end
  end

  # --- delete_lowest_confidence ---

  describe '#delete_lowest_confidence' do
    it 'removes the N traces with the lowest confidence for a given type' do
      t1 = trace_helper.new_trace(type: :semantic, content_payload: {})
      t1[:confidence] = 0.1
      t2 = trace_helper.new_trace(type: :semantic, content_payload: {})
      t2[:confidence] = 0.9
      store.store(t1)
      store.store(t2)

      store.delete_lowest_confidence(trace_type: :semantic, count: 1)

      expect(store.retrieve(t1[:trace_id])).to be_nil
      expect(store.retrieve(t2[:trace_id])).not_to be_nil
    end

    it 'does not raise when db not ready' do
      db.drop_table(:memory_traces)
      expect { store.delete_lowest_confidence(trace_type: :semantic, count: 1) }.not_to raise_error
    end
  end

  # --- delete_least_recently_used ---

  describe '#delete_least_recently_used' do
    it 'removes the N least recently reinforced traces' do
      older = trace_helper.new_trace(type: :episodic, content_payload: {})
      newer = trace_helper.new_trace(type: :episodic, content_payload: {})
      older[:last_reinforced] = Time.now.utc - 3600
      newer[:last_reinforced] = Time.now.utc

      store.store(older)
      store.store(newer)

      store.delete_least_recently_used(trace_type: :episodic, count: 1)

      expect(store.retrieve(older[:trace_id])).to be_nil
      expect(store.retrieve(newer[:trace_id])).not_to be_nil
    end

    it 'does not raise when db not ready' do
      db.drop_table(:memory_traces)
      expect { store.delete_least_recently_used(trace_type: :episodic, count: 1) }.not_to raise_error
    end
  end

  # --- firmware_traces ---

  describe '#firmware_traces' do
    it 'returns only firmware-type traces' do
      store.store(firmware_trace)
      store.store(semantic_trace)

      results = store.firmware_traces
      expect(results.size).to eq(1)
      expect(results.first[:trace_type]).to eq(:firmware)
    end
  end

  # --- flush ---

  describe '#flush' do
    it 'is a no-op and does not raise' do
      expect { store.flush }.not_to raise_error
    end

    it 'returns nil' do
      expect(store.flush).to be_nil
    end
  end

  # --- plain-text content round-trip (log spam regression) ---

  describe 'plain-text content deserialization' do
    it 'returns plain-text content as-is without logging errors' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: 'It appears the service is down.')
      store.store(trace)

      expect(store).not_to receive(:log)
      result = store.retrieve(trace[:trace_id])
      expect(result[:content]).to eq('It appears the service is down.')
    end

    it 'parses JSON object content into a hash' do
      trace = trace_helper.new_trace(type: :semantic, content_payload: { fact: 'ruby' })
      store.store(trace)

      result = store.retrieve(trace[:trace_id])
      expect(result[:content]).to be_a(Hash)
    end

    it 'does not log errors when domain_tags column is nil' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: 'hello')
      store.store(trace)

      Legion::Data::Model::Memory::Trace.where(trace_id: trace[:trace_id]).update(domain_tags: nil)

      expect(store).not_to receive(:log)
      result = store.retrieve(trace[:trace_id])
      expect(result[:domain_tags]).to eq([])
    end

    it 'does not log errors when associations column is nil' do
      trace = trace_helper.new_trace(type: :episodic, content_payload: 'hello')
      store.store(trace)

      Legion::Data::Model::Memory::Trace.where(trace_id: trace[:trace_id]).update(associations: nil)

      expect(store).not_to receive(:log)
      result = store.retrieve(trace[:trace_id])
      expect(result[:associated_traces]).to eq([])
    end

    it 'generates no ERROR log lines during a bulk read with mixed content types' do
      plain_trace = trace_helper.new_trace(type: :episodic, content_payload: 'Hello, I am plain text')
      json_trace  = trace_helper.new_trace(type: :semantic, content_payload: { fact: 'structured' })
      store.store(plain_trace)
      store.store(json_trace)

      log_double = double('log', debug: nil, info: nil, warn: nil)
      allow(store).to receive(:log).and_return(log_double)
      expect(log_double).not_to receive(:error)

      results = store.all_traces
      expect(results.size).to eq(2)
    end
  end
end
