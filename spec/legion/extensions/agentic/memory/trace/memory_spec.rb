# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/shared_sql_context'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace do
  it 'has a version number' do
    expect(Legion::Extensions::Agentic::Memory::Trace::VERSION).not_to be_nil
  end

  it 'has a version that is a string' do
    expect(Legion::Extensions::Agentic::Memory::Trace::VERSION).to be_a(String)
  end

  describe '.local_database' do
    include_context 'with local memory SQLite'

    it 'checks the current connection even when the model classes are already loaded' do
      expect(described_class.local_database).to equal(db)
      other = Sequel.sqlite
      allow(Legion::Data::Local).to receive(:connection).and_return(other)
      expect(described_class.local_database).to be_nil
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new
      result = client.store_trace(type: :semantic, content_payload: {}, agent_id: 'agent', identity: 'person', domain_tags: ['owner:person'])
      expect(result).to include(success: false, stored: false, reason: :local_store_unavailable)
      allow(Legion::Data::Local).to receive(:connection).and_return(db)
      expect(described_class.local_database).to equal(db)
    ensure
      other&.disconnect
    end

    it 'requires the associations model even for an empty trace store' do
      db.drop_table(:memory_associations)
      expect(described_class.local_database).to be_nil
    end
  end

  describe '.shared_store' do
    let(:config) { Legion::Extensions::Agentic::Memory.default_settings.merge(agent_id: 'agent-1') }

    before do
      described_class.reset_store!
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
    end

    after { described_class.reset_store! }

    it 'prefers the agent-local store when local persistence is available' do
      allow(described_class).to receive(:local_database).and_return(double('local database'))
      allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store).to receive(:new).with(partition_id: 'agent-1').and_return(:local_store)

      expect(described_class.shared_store).to eq(:local_store)
    end

    it 'uses the configured agent partition for the fallback cache' do
      allow(described_class).to receive_messages(local_database: nil, shared_sql_adapter?: false, cache_connected?: true)
      expect(Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore).to receive(:new).with(partition_id: 'agent-1').and_return(:cache_store)

      expect(described_class.shared_store).to eq(:cache_store)
    end

    context 'with a shared adapter' do
      include_context 'with shared memory SQL'

      before do
        allow(db).to receive(:adapter_scheme).and_return(:postgres)
        allow(Legion::Cache).to receive(:connected?).and_return(false)
      end

      it 'uses the shared Postgres store when trace_store is explicitly shared' do
        config.merge!(trace_store: 'shared', tenant_id: 'tenant-1')
        expect(described_class).not_to receive(:local_database)
        expect(Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore).to receive(:new)
          .with(tenant_id: 'tenant-1', agent_id: 'agent-1').and_call_original
        expect(described_class.shared_store).to be_a(Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore)
      end

      %i[memory_traces memory_associations].each do |table|
        it "falls back from Postgres when user lacks INSERT privilege on #{table}" do
          allow(Legion::Data).to receive(:can_write?).and_return(true)
          expect(Legion::Data).to receive(:can_write?).with(table).and_return(false)
          fallback = described_class.shared_store
          expect(fallback).to be_a(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)
          expect(fallback.partition_id).to eq('agent-1')
        end
      end
    end
  end
end
