# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/shared_sql_context'
require 'legion/extensions/agentic/memory/trace/sqlite_context'
require 'tmpdir'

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

    context 'when Data reconnects with the same agent settings' do
      include_context 'with local memory SQLite'

      around do |example|
        Dir.mktmpdir('memory-reconnect-') do |directory|
          @path = File.join(directory, 'first.sqlite')
          example.run
        end
      end

      let(:db) { Sequel.sqlite(@path) }
      let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new }

      def other_file
        database = Sequel.sqlite(File.join(File.dirname(@path), 'other.sqlite'))
        migrations = File.expand_path('../../../../../../lib/legion/extensions/agentic/memory/trace/local_migrations', __dir__)
        Sequel::TimestampMigrator.new(database, migrations).run
        database
      end

      it 'never carries records into a new file or falls back while the old connection is missing' do
        id = client.store_trace(type: :semantic, content_payload: 'original').fetch(:trace_id)
        allow(Legion::Data::Local).to receive(:connection).and_return(nil)
        expect(client.trace(trace_id: id)).to include(success: false, found: false, reason: :persistence_failed)
        expect(client.store_trace(type: :semantic, content_payload: 'lost')).to include(success: false, stored: false)
        replacement = other_file
        allow(Legion::Data::Local).to receive(:connection).and_return(replacement)
        expect(client.trace(trace_id: id)).to include(found: false)
        client.store_trace(type: :semantic, content_payload: 'replacement')
        expect(client.store.all_traces.map { |row| row[:content_payload] }).to eq(['replacement'])
        allow(Legion::Data::Local).to receive(:connection).and_return(db)
        expect(client.store.all_traces.map { |row| row[:content_payload] }).to eq(['original'])
      ensure
        replacement&.disconnect
      end

      it 'keeps staged changes pinned for retry without restoring them in another file' do
        pending = client.store
        row = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(type: :semantic, content_payload: 'staged')
        id = pending.write_trace(trace: row)
        replacement = other_file
        allow(Legion::Data::Local).to receive(:connection).and_return(replacement)
        expect(client.store_trace(type: :semantic, content_payload: 'other')).to include(success: false, stored: false)
        expect { pending.flush }.to raise_error(Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict)
        expect(client.retrieve_by_type(type: :semantic, agent_id: 'agent-1')).to include(success: true, count: 0)
        allow(Legion::Data::Local).to receive(:connection).and_return(db)
        expect(client.store).to equal(pending)
        expect(pending.flush).to be(true)
        expect(client.trace(trace_id: id, agent_id: 'agent-1')).to include(success: true, found: true)
      ensure
        replacement&.disconnect
      end

      it 'reopens a clean view on the same file and invalidates the old maintenance receipt' do
        first = client.store_trace(type: :semantic, content_payload: 'first')
        original = client.store
        pinned = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: original)
        client.decay_cycle(tick_count: 1)
        expect(described_class.last_maintenance_summary(agent_id: 'agent-1')).to include(total: 1)
        db.disconnect
        next_db = Sequel.sqlite(@path)
        allow(Legion::Data::Local).to receive(:connection).and_return(next_db)
        expect(described_class.cached_store).to be_nil
        expect(described_class.last_maintenance_summary(agent_id: 'agent-1')).to be_nil
        expect(client.trace(trace_id: first.fetch(:trace_id))).to include(found: true)
        expect(client.store).not_to equal(original)
        expect(pinned.store).to equal(original)
        expect(pinned.store_trace(type: :semantic, content_payload: 'stale')).to include(success: false, stored: false)
        expect(client.store_trace(type: :semantic, content_payload: 'second')).to have_key(:trace_id)
        expect(client.retrieve_by_type(agent_id: 'agent-1', type: :semantic)).to include(count: 2)
        expect(original.count).to eq(1)
      ensure
        next_db&.disconnect
      end
    end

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
