# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation, 'scheduled trace maintenance' do
  include_context 'with local memory SQLite'

  let(:memory) { Legion::Extensions::Agentic::Memory::Trace }
  let(:rows) { Legion::Data::Model::Local::Memory::Trace.on(database: db) }
  let(:old) { (Time.now.utc - 604_800).floor }
  let(:settings) { Legion::Extensions::Agentic::Memory.default_settings }

  around do |example|
    settings[:trace][:local_batch_size] = 2
    Legion::Settings.with_overlay(extensions: { agentic: { memory: settings } }) { example.run }
  end

  def add(id, partition: 'default', **fields)
    rows.insert({ trace_id: id, partition_id: partition, trace_type: 'semantic', content: 'sample',
                  domain_tags: '[]', strength: 0.7, peak_strength: 0.7, emotional_intensity: nil, created_at: old,
                  last_reinforced: old, last_decayed: old, storage_tier: 'hot' }.merge(fields))
  end

  def processed
    rows.exclude(last_decayed: old).order(:id).select_map(:trace_id)
  end

  %i[decay_cycle migrate_tier].each do |operation|
    it "defers scheduled #{operation} after a pool timeout and retries only the first page" do
      5.times { |i| add("t#{i}") }
      allow(memory).to receive_messages(shared_sql_adapter?: false, cache_connected?: false)
      allow(memory).to receive(:handle_exception).and_call_original
      expect(memory).not_to receive(:shared_store)
      attempts = 0
      allow(db.pool).to receive(:hold).and_wrap_original do |acquire, *args, &block|
        attempts += 1
        raise Sequel::PoolTimeout, 'readiness timeout' if attempts == 1

        acquire.call(*args, &block)
      end

      result = described_class.public_send(operation, scheduled: true)
      expect(memory.cached_store).to be_nil
      expect(result).to include(deferred: true, reason: :storage_unavailable)
      expect(attempts).to eq(1)
      expect(memory).to have_received(:handle_exception).with(
        an_object_having_attributes(message: 'Memory storage failed (Sequel::PoolTimeout)'),
        level: :warn, operation: :memory_local_readiness
      ).once
      expect(memory.last_maintenance_summary).to be_nil
      expect(processed).to be_empty
      expect(described_class.public_send(operation, scheduled: true)).to include(examined: 2, more: true)
      changed = operation == :decay_cycle ? processed : rows.where(storage_tier: 'warm').order(:id).select_map(:trace_id)
      expect(changed).to eq(%w[t0 t1])
      expect(memory.cached_store).to be_nil
    end
  end

  it 'retains the bounded memory-only path when no local database is connected' do
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    allow(memory).to receive_messages(shared_sql_adapter?: false, cache_connected?: false)
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new
    3.times { client.store_trace(type: :semantic, content_payload: 'sample') }

    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, more: true)
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 1, more: false)
    expect(memory.cached_store).to be_bound_to(database: nil)
  end

  it 'keeps an early memory store usable without treating its work as hosted SQLite maintenance' do
    allow(memory).to receive_messages(shared_sql_adapter?: false, cache_connected?: false)
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new
    3.times { client.store_trace(type: :semantic, content_payload: 'sample') }
    original = client.store
    allow(Legion::Data::Local).to receive(:connected?).and_return(true)
    add('hosted', partition: 'active')
    boot = { agent_id: 'active', generation: Object.new.freeze }
    expect(memory.bind_maintenance!(boot: boot)).to be(true)
    allow(db.pool).to receive(:hold).and_raise(Sequel::PoolTimeout)

    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, more: true)
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 1, more: false)
    expect(described_class.decay_cycle(scheduled: true, store: original)).to include(examined: 2)
    expect(memory.cached_store).to equal(original)
    expect(memory.last_maintenance_summary(**boot)).to be_nil
    allow(db.pool).to receive(:hold).and_call_original
    expect(processed).to be_empty
    described_class.decay_cycle(scheduled: true)
    expect(processed).to eq(['hosted'])
  end

  it 'defers a SQLite-bound pass until the original handle is available' do
    3.times { |i| add("t#{i}") }
    original = memory.shared_store
    allow(db.pool).to receive(:hold).and_raise(Sequel::PoolTimeout)
    expect(described_class.decay_cycle(scheduled: true)).to include(deferred: true, reason: :storage_unavailable)
    expect(memory.cached_store).to equal(original)
    allow(db.pool).to receive(:hold).and_call_original
    expect(processed).to be_empty
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, decayed: 2)
  end

  it 'keeps a cold default store cold and resumes the original pass despite appends and a reset' do
    5.times { |i| add("t#{i}") }
    expect(memory).not_to receive(:shared_store)
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, decayed: 2, more: true)
    expect(processed).to eq(%w[t0 t1])
    expect(memory.cached_store).to be_nil
    memory.reset_store!
    add('later')
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, decayed: 2, more: true)
    expect(processed).to eq(%w[t0 t1 t2 t3])
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 1, decayed: 1, more: false)
    expect(processed).to eq(%w[t0 t1 t2 t3 t4])
    expect(memory.cached_store).to be_nil
    3.times { described_class.decay_cycle(scheduled: true) }
    expect(processed.last).to eq('later')
  end

  it 'leaves every protected row alone while moving past pages without eligible work' do
    add('issue', unresolved: true, strength: 0.0)
    add('permanent', trace_type: 'firmware')
    add('person', domain_tags: '["owner:one"]')
    add('other', domain_tags: '["partner:two"]')
    add('eligible')
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, decayed: 0, pruned: 0, more: true)
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, decayed: 0, more: true)
    expect(described_class.decay_cycle(scheduled: true)).to include(decayed: 1, more: false)
    expect(processed).to eq(['eligible'])
    expect(rows.count).to eq(5)
  end

  it 'uses distinct tier and decay checkpoints and preserves the explicit full pass' do
    5.times { |i| add("t#{i}") }
    expect(described_class.migrate_tier(scheduled: true)).to include(migrated: 2, examined: 2, more: true)
    expect(processed).to be_empty
    expect(described_class.decay_cycle(scheduled: true)).to include(decayed: 2, more: true)
    expect(processed).to eq(%w[t0 t1])
    memory.reset_store!
    expect(described_class.migrate_tier(scheduled: true)).to include(migrated: 2)
    expect(rows.order(:id).select_map(:storage_tier)).to eq(%w[warm warm warm warm hot])
    expect(described_class.migrate_tier).to include(migrated: 1)
    expect(described_class.decay_cycle).to include(total: 5, decayed: 5)
  end

  it 'shares a one-row allowance fairly across both partitions after every restart' do
    settings[:trace][:local_batch_size] = 1
    3.times do |i|
      add("main#{i}")
      add("host#{i}", partition: 'active')
    end
    6.times do |i|
      memory.reset_store!
      boot = { agent_id: 'active', generation: Object.new.freeze }
      expect(memory.bind_maintenance!(boot: boot)).to be(true)
      result = described_class.decay_cycle(scheduled: true)
      if i.even?
        expect(result).to include(examined: 1, decayed: 1)
        expect(memory.last_maintenance_summary(**boot)).to be_nil
      else
        expect(result).to include(deferred: true, reason: :batch_limit)
        expect(memory.last_maintenance_summary(**boot)).to include(examined: 1, decayed: 1)
      end
      expect(processed.size).to eq(i + 1)
    end
  end

  it 'updates live records without flushing a pending edit or ignoring new rows' do
    add('first')
    add('second')
    store = memory.shared_store
    expect(store).not_to receive(:all_traces)
    edit = store.trace(trace_id: 'second').merge(confidence: 0.84)
    store.write_trace(trace: edit)
    add('submitted-later')
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, decayed: 1)
    expect(store.trace(trace_id: 'first')[:strength]).to be < 0.7
    expect(store.trace(trace_id: 'second')[:confidence]).to eq(0.84)
    expect(rows.where(trace_id: 'second').get(:confidence)).not_to eq(0.84)
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 1, decayed: 1)
    expect(processed).to eq(%w[first submitted-later])
    expect(store.pending_changes?).to be(true)
    expect(store.flush).to be(true)
    expect(rows.where(trace_id: 'second').get(:confidence)).to eq(0.84)
  end

  it 'rolls back both warm and newly loaded records if the shared checkpoint fails' do
    add('warm')
    store = memory.shared_store
    add('late')
    pages = Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenancePage
    allow(pages).to receive(:new).and_wrap_original do |original, **args|
      original.call(**args).tap do |page|
        allow(page).to receive(:advance!) do
          expect(processed).to eq(%w[warm late])
          expect(store.trace(trace_id: 'warm')[:strength]).to eq(0.7)
          false
        end
      end
    end
    expect(described_class.decay_cycle(scheduled: true)).to include(deferred: true, reason: :interrupted)
    expect(processed).to be_empty
    expect(rows.select_map(:strength)).to eq([0.7, 0.7])
    expect(store.trace(trace_id: 'warm')[:strength]).to eq(0.7)
    allow(pages).to receive(:new).and_call_original
    expect(described_class.decay_cycle(scheduled: true)).to include(decayed: 2)
    expect(store.trace(trace_id: 'warm')[:strength]).to be < 0.7
  end

  it 'does not advance past an interrupted warm write in a mixed page' do
    add('warm')
    store = memory.shared_store
    add('late')
    allow(store).to receive(:write_maintenance!).and_raise(Sequel::Rollback)
    expect(described_class.decay_cycle(scheduled: true)).to include(deferred: true, reason: :interrupted)
    expect(processed).to be_empty
    allow(store).to receive(:write_maintenance!).and_call_original
    expect(described_class.decay_cycle(scheduled: true)).to include(decayed: 2)
  end

  it 'rolls back a page when the cursor cannot commit and then retries the same records' do
    3.times { |i| add("t#{i}") }
    pages = Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenancePage
    allow(pages).to receive(:new).and_wrap_original do |original, **args|
      original.call(**args).tap { |page| allow(page).to receive(:advance!).and_return(false) }
    end
    expect(described_class.decay_cycle(scheduled: true)).to include(deferred: true, reason: :interrupted)
    expect(memory.last_maintenance_summary).to be_nil
    expect(processed).to be_empty
    allow(pages).to receive(:new).and_call_original
    expect(described_class.decay_cycle(scheduled: true)).to include(examined: 2, decayed: 2)
    expect(processed).to eq(%w[t0 t1])
  end

  it 'checks quota on a cold local partition without loading a full store' do
    settings[:quota][:max_traces] = 2
    5.times { |i| add("t#{i}") }
    expect(memory).not_to receive(:shared_store)
    allow(db.pool).to receive(:hold).and_raise(Sequel::PoolTimeout)
    expect(described_class.enforce_quota(scheduled: true)).to include(deferred: true, reason: :storage_unavailable, evicted: 0)
    allow(db.pool).to receive(:hold).and_call_original
    expect(rows.count).to eq(5)
    expect(described_class.enforce_quota(scheduled: true)).to include(evicted: 2, within_limits: false)
    expect(rows.count).to eq(3)
    expect(memory.cached_store).to be_nil
  end
end
