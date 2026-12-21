# frozen_string_literal: true

RSpec.describe Legion::Extensions::Agentic::Memory::Trace do
  it 'has a version number' do
    expect(Legion::Extensions::Agentic::Memory::Trace::VERSION).not_to be_nil
  end

  it 'has a version that is a string' do
    expect(Legion::Extensions::Agentic::Memory::Trace::VERSION).to be_a(String)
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
      allow(described_class).to receive(:local_store_available?).and_return(true)
      allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store).to receive(:new).with(partition_id: 'agent-1').and_return(:local_store)

      expect(described_class.shared_store).to eq(:local_store)
    end

    it 'uses the configured agent partition for the fallback cache' do
      allow(described_class).to receive_messages(local_store_available?: false, postgres_available?: false, cache_connected?: true)
      expect(Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore).to receive(:new).with(partition_id: 'agent-1').and_return(:cache_store)

      expect(described_class.shared_store).to eq(:cache_store)
    end

    it 'uses the shared Postgres store when trace_store is explicitly shared' do
      allow(described_class).to receive(:local_store_available?).and_return(true)
      config.merge!(trace_store: 'shared', tenant_id: 'tenant-1')
      allow(described_class).to receive(:postgres_available?).and_return(true)
      allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore).to receive(:new)
        .with(tenant_id: 'tenant-1', agent_id: 'agent-1')
        .and_return(:shared_store)

      expect(described_class.shared_store).to eq(:shared_store)
    end

    it 'falls back from Postgres when user lacks INSERT privilege on memory_traces' do
      allow(described_class).to receive(:local_store_available?).and_return(false)

      conn = double('connection', adapter_scheme: :postgres)
      allow(conn).to receive(:table_exists?).and_return(true)
      allow(Legion::Data::Connection).to receive(:sequel).and_return(conn)
      allow(Legion::Data).to receive(:can_write?).with(:memory_traces).and_return(false)
      allow(Legion::Data).to receive(:can_write?).with(:memory_associations).and_return(true)

      allow(Legion::Cache).to receive(:connected?).and_return(false)
      allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store).to receive(:new).with(partition_id: 'agent-1').and_return(:fallback_store)

      expect(described_class.shared_store).to eq(:fallback_store)
    end

    it 'falls back from Postgres when user lacks INSERT privilege on memory_associations' do
      allow(described_class).to receive(:local_store_available?).and_return(false)

      conn = double('connection', adapter_scheme: :postgres)
      allow(conn).to receive(:table_exists?).and_return(true)
      allow(Legion::Data::Connection).to receive(:sequel).and_return(conn)
      allow(Legion::Data).to receive(:can_write?).with(:memory_traces).and_return(true)
      allow(Legion::Data).to receive(:can_write?).with(:memory_associations).and_return(false)

      allow(Legion::Cache).to receive(:connected?).and_return(false)
      allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store).to receive(:new).with(partition_id: 'agent-1').and_return(:fallback_store)

      expect(described_class.shared_store).to eq(:fallback_store)
    end
  end
end
