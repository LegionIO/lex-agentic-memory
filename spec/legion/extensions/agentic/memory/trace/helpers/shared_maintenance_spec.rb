# frozen_string_literal: true

require 'spec_helper'
require 'concurrent/promises'
require 'legion/extensions/agentic/memory/trace/shared_sql_context'

RSpec.describe 'shared trace maintenance pages' do
  def seed(id)
    trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
      type: :semantic, content_payload: { item: id }, partition_id: 'agent-a'
    )
    expect(store.write_trace(trace: trace.merge(trace_id: id))).to eq(id)
    store.flush
  end

  def page(kind: :tier, limit: 2, result: true)
    measurement = nil
    returned = store.maintenance_slice(kind: kind, limit: limit) do |traces, more:, examined:|
      measurement = { ids: traces.map { |trace| trace.fetch(:trace_id) }, more: more, examined: examined }
      result
    end
    expect(returned).to equal(result)
    measurement
  end

  shared_examples 'bounded shared maintenance' do
    it 'advances once per successful page and leaves later inserts for the next sweep' do
      expect(page).to eq(ids: [], more: false, examined: 0)
      %w[first second third fourth fifth].each { |id| seed(id) }
      expect(store).not_to receive(:all_traces)
      expect(store).not_to receive(:count)
      expect(store).not_to receive(:quota_count)
      [nil, false, { success: false }, { deferred: true }, { error: :unavailable }].each do |failure|
        expect(page(result: failure)).to eq(ids: %w[first second], more: true, examined: 2)
      end
      expect { store.maintenance_slice(kind: :tier, limit: 2) { raise IOError, 'interrupted' } }.to raise_error(IOError)
      expect(page).to eq(ids: %w[first second], more: true, examined: 2)
      seed('newer')
      expect(page).to eq(ids: %w[third fourth], more: true, examined: 2)
      expect(page(kind: :decay)).to eq(ids: %w[first second], more: true, examined: 2)
      expect(page).to eq(ids: ['fifth'], more: false, examined: 1)
      expect(page(limit: 1)).to eq(ids: ['first'], more: true, examined: 1)
    end

    it 'keeps a later cursor when an overlapping callback returns late' do
      %w[a b c].each { |id| seed(id) }
      store.maintenance_slice(kind: :tier, limit: 1) do
        expect(page(limit: 1)[:ids]).to eq(['a'])
        expect(page(limit: 1)[:ids]).to eq(['b'])
        true
      end
      expect(page(limit: 1)).to eq(ids: ['c'], more: false, examined: 1)
    end

    it 'updates only maintenance fields and prunes only the selected trace' do
      %w[a b c].each { |id| seed(id) }
      stamp = Time.local(2026, 12, 1)
      counts = store.maintenance_slice(kind: :decay, limit: 2) do |traces, **|
        store.maintain_batch(traces: traces) do |row|
          next :prune if row[:trace_id] == 'b'

          { strength: 0.2, last_decayed: stamp, storage_tier: :warm, content_payload: 'unexpected' }
        end
      end
      expect(counts).to eq(updated: 1, removed: 1)
      expect(store.trace(trace_id: 'a')).to include(content_payload: { item: 'a' }, strength: 0.2, storage_tier: :warm, last_decayed: stamp)
      expect(store.trace(trace_id: 'b')).to be_nil
      expect(store.trace(trace_id: 'c')).to include(storage_tier: :hot)
      expect(page(kind: :decay)[:ids]).to eq(['c'])
    end

    it 'allows foreground writes in the callback and never overwrites reinforcement or recreates a deleted trace' do
      %w[a b].each { |id| seed(id) }
      counts = store.maintenance_slice(kind: :decay, limit: 2) do |traces, **|
        store.maintain_batch(traces: traces) do |row|
          if row[:trace_id] == 'a'
            current = store.trace(trace_id: 'a')
            store.write_trace(trace: current.merge(reinforcement_count: 5, strength: 0.9))
            next :prune
          end

          store.delete_trace(trace_id: 'b')
          { storage_tier: :cold }
        end
      end
      expect(counts).to eq(updated: 0, removed: 0)
      expect(store.trace(trace_id: 'a')).to include(reinforcement_count: 5, strength: 0.9)
      expect(store.trace(trace_id: 'b')).to be_nil
    end
  end

  context 'with the named shared SQL models' do
    include_context 'with shared memory SQL'

    let(:store) { Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore.new(tenant_id: 'tenant-a', agent_id: 'agent-a') }
    let(:model) { Legion::Data::Model::Memory::Trace }

    before do
      allow(Legion::Data).to receive(:can_write?).with(:memory_traces).and_return(true)
      allow(Legion::Data).to receive(:can_write?).with(:memory_associations).and_return(true)
      allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier).to receive(:available?).and_return(false)
    end

    include_examples 'bounded shared maintenance'

    it 'counts inspected rows while keeping private, malformed and operational records out of the page' do
      %w[foreign tenant private malformed log visible].each { |id| seed(id) }
      model.where(trace_id: 'foreign').update(agent_id: 'agent-b')
      model.where(trace_id: 'tenant').update(tenant_id: 'tenant-b')
      model.where(trace_id: 'private').update(domain_tags: Legion::JSON.dump(['owner:person']))
      model.where(trace_id: 'malformed').update(domain_tags: 'bad tags')
      model.where(trace_id: 'log').update(trace_type: 'episodic', unresolved: true, content: '[Service] retry',
                                          domain_tags: Legion::JSON.dump(%w[error service]))
      expect(store).not_to receive(:deserialize_trace)
      expect(page).to eq(ids: [], more: true, examined: 2)
      expect(page).to eq(ids: ['visible'], more: false, examined: 2)
    end

    it 'rechecks ownership before updating or pruning a row' do
      %w[private reassigned].each { |id| seed(id) }
      counts = store.maintenance_slice(kind: :tier, limit: 2) do |traces, **|
        expect(db.in_transaction?).to be(false)
        model.where(trace_id: 'private').update(domain_tags: Legion::JSON.dump(['partner:other']))
        model.where(trace_id: 'reassigned').update(tenant_id: 'tenant-b')
        store.maintain_batch(traces: traces) { |trace| trace[:trace_id] == 'private' ? :prune : { storage_tier: :cold } }
      end
      expect(counts).to eq(updated: 0, removed: 0)
      expect(model.order(:id).select_map(:storage_tier)).to eq(%w[hot hot])
    end
  end

  context 'with the partition cache' do
    let(:cache) { {} }
    let(:store) { Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore.new(partition_id: 'agent-a') }

    before do
      allow(Legion::Cache).to receive(:get) { |key, **| cache[key]&.dup }
      allow(Legion::Cache).to receive(:set) { |key, value, **| cache[key] = value.dup }
      allow(Legion::Cache).to receive(:delete) { |key, **| cache.delete(key) }
    end

    include_examples 'bounded shared maintenance'

    %i[cache_set cache_delete].each do |operation|
      it "admits foreground edits during a scheduled #{operation} and retains them for the next flush" do
        seed('live')
        original = store.trace(trace_id: 'live')
        entered = Queue.new
        resume = Queue.new
        pause = true
        allow(store).to receive(operation).and_wrap_original do |method, key, *args, **opts|
          if pause && key.end_with?('trace:live')
            pause = false
            entered << true
            resume.pop(timeout: 5)
          end
          method.call(key, *args, **opts)
        end
        worker = Concurrent::Promises.future do
          store.maintenance_slice(kind: :decay, limit: 1) do |traces, **|
            store.maintain_batch(traces: traces) { operation == :cache_delete ? :prune : { strength: 0.1 } }
          end
        end
        expect(entered.pop(timeout: 2)).to be(true)
        foreground = Concurrent::Promises.future do
          saved = store.write_trace(trace: original.merge(strength: 0.9, reinforcement_count: 5))
          expect { store.flush }.to raise_error(IOError, /publication in progress/)
          saved
        end
        expect(foreground.value!(2)).to eq('live')
        resume << true
        expect(worker.value!(5)).to include(deferred: true, updated: 0, removed: 0)
        expect(store.flush).to be(true)
        store.reload
        expect(store.trace(trace_id: 'live')).to include(reinforcement_count: 5, strength: 0.9)
      ensure
        resume << true if resume
        worker&.wait(5)
        foreground&.wait(5)
      end
    end

    it 'does not acknowledge a public delete during a competing publication' do
      seed('live')
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
      allow(store).to receive(:cache_set).and_wrap_original do |write, key, *args, **options|
        expect(client.delete_trace(trace_id: 'live')).to include(success: false, deleted: false, reason: :persistence_failed) if key.end_with?('trace:live')
        write.call(key, *args, **options)
      end
      store.write_trace(trace: store.trace(trace_id: 'live').merge(strength: 0.9))
      expect { store.flush }.to raise_error(IOError, /changed during publication/)
      reopened = Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore.new(partition_id: 'agent-a')
      expect(reopened.trace(trace_id: 'live')).to include(strength: 0.9)
      expect(store.flush).to be(true)
      reopened.reload
      expect(reopened.trace(trace_id: 'live')).to be_nil
    end

    it 'persists just the selected key and rebuilds its page index on reload' do
      %w[a b c].each { |id| seed(id) }
      allow(store).to receive(:cache_set).and_call_original
      store.maintenance_slice(kind: :tier, limit: 1) do |traces, **|
        store.maintain_batch(traces: traces) { { storage_tier: :cold } }
      end
      expect(store).to have_received(:cache_set).once.with(/trace:a\z/, anything, ttl: anything)
      store.reload
      expect(page[:ids]).to eq(%w[a b])
      expect(store.trace(trace_id: 'a')).to include(storage_tier: :cold)
    end
  end
end
