# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'
require 'tmpdir'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace, 'hosted public decay' do
  include_context 'with local memory SQLite'

  let(:boot) { { agent_id: 'active', generation: Object.new.freeze }.freeze }
  let(:config) { Legion::Extensions::Agentic::Memory.default_settings }
  let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new }
  let(:runner) { Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation }
  let(:store_class) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store }
  let(:rows) { Legion::Data::Model::Local::Memory::Trace.on(database: db) }

  around do |example|
    config[:trace][:local_batch_size] = 2
    Legion::Settings.with_overlay(extensions: { agentic: { memory: config } }) { example.run }
  end

  def seed(type: :semantic, agent_id: 'active', **)
    client.store_trace(type: type, agent_id: agent_id, content_payload: 'fixture', **).fetch(:trace_id)
  end

  private :seed

  it 'exposes only the current host agent ID without opening a shared store or probing SQLite again' do
    expect(described_class.bound_agent_id).to be_nil
    expect(described_class.bind_maintenance!(boot: boot)).to be(true)
    expect(described_class).not_to receive(:shared_store)
    expect(described_class).not_to receive(:local_database)
    expect(described_class.bound_agent_id(identity: 'ignored', agent_id: 'wrong')).to eq('active')
    expect(described_class.bound_agent_id).to be_frozen
    config[:tenant_id] = 'different'
    expect(described_class.bound_agent_id).to be_nil
    config[:tenant_id] = nil
    config[:trace_store] = :shared
    expect(described_class.bound_agent_id).to be_nil
    config[:trace_store] = :local
    config[:agent_id] = 'wrong'
    expect(described_class.bound_agent_id).to be_nil
  end

  it 'drops the host agent at shutdown or unbind and only returns the reloaded boot' do
    described_class.bind_maintenance!(boot: boot)
    expect(described_class.bound_agent_id).to eq('active')
    Legion::Settings.with_overlay(client: { shutting_down: true }) do
      expect(described_class.bound_agent_id).to be_nil
      described_class.bind_maintenance!(boot: nil)
    end
    expect(described_class.bound_agent_id).to be_nil
    described_class.bind_maintenance!(boot: { agent_id: 'next', generation: Object.new.freeze })
    expect(described_class.bound_agent_id).to eq('next')
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    expect(described_class.bound_agent_id).to be_nil
  end

  it 'refuses a host that unbinds during the lookup' do
    described_class.bind_maintenance!(boot: boot)
    allow(described_class).to receive(:local_data_connection) do
      described_class.bind_maintenance!(boot: nil)
      db
    end
    expect(described_class.bound_agent_id).to be_nil
  end

  it 'retains the existing default store while rotating one bounded public page per scheduled pass' do
    original = client.store
    shared = seed(agent_id: nil)
    ids = Array.new(4) { seed }
    protected_ids = [
      seed(unresolved: true), seed(type: :firmware), seed(agent_id: 'different'),
      seed(identity: 'one', domain_tags: ['owner:one']), seed(identity: 'two', domain_tags: ['partner:two'])
    ]
    protected_rows = rows.where(trace_id: protected_ids)
    before = protected_rows.all
    old = Time.utc(2021)
    rows.where(trace_id: ids).update(last_decayed: old)
    expect(described_class.bind_maintenance!(boot: boot)).to be(true)

    (1..4).each do |processed|
      primary = runner.decay_cycle(scheduled: true)
      expect(primary).to include(total: 1, remaining: 1)
      expect(described_class.last_maintenance_summary).to eq(primary)
      measured = described_class.last_maintenance_summary(**boot)
      expect(measured).to include(total: 1, remaining: 1, decayed: 1, pruned: 0)
      expect(primary[:examined] + measured[:examined]).to eq(config[:trace][:local_batch_size])
      expect(measured).to be_frozen
      expect(measured[:maintained_at]).to be_frozen
      expect(rows.where(trace_id: ids).exclude(last_decayed: old).count).to eq(processed)
      expect(described_class.bind_maintenance!(boot: boot.dup)).to be(true)
      expect(described_class.last_maintenance_summary(**boot)).to equal(measured)
    end

    expect(client.store).to equal(original)
    expect(client.trace(trace_id: shared)).to include(found: true)
    expect(config[:agent_id]).to eq('default')
    expect(config[:snapshot][:enabled]).to be(false)
    expect(protected_rows.all).to eq(before)
    expect(described_class.last_maintenance_summary(agent_id: 'active')).to be_nil
    expect(described_class.last_maintenance_summary(**boot, agent_id: 'different')).to be_nil
    expect(described_class.last_maintenance_summary(**boot, generation: Object.new.freeze)).to be_nil
  end

  it 'does not delete an additional public trace even below the ordinary prune threshold' do
    id = seed
    rows.where(trace_id: id).update(strength: 0.0)
    described_class.bind_maintenance!(boot: boot)
    runner.decay_cycle(scheduled: true)
    expect(client.trace(trace_id: id, agent_id: 'active')).to include(found: true)
    expect(described_class.last_maintenance_summary(**boot)).to include(pruned: 0, total: 1, remaining: 1)
  end

  it 'reuses the existing completed pass when the configured store already belongs to the host' do
    config[:agent_id] = 'active'
    seed(agent_id: nil)
    described_class.bind_maintenance!(boot: boot)
    expect(store_class).not_to receive(:new)
    result = runner.decay_cycle(scheduled: true)
    expect(described_class.last_maintenance_summary(**boot)).to eq(result)
  end

  it 'denies a different configured agent, a shared backend, an invalid token or missing SQLite' do
    expect(described_class.bind_maintenance!(boot: boot.merge(generation: 'value'))).to be(false)
    config[:agent_id] = 'other'
    expect(described_class.bind_maintenance!(boot: boot)).to be(false)
    config.merge!(agent_id: 'default', trace_store: :shared)
    expect(described_class.bind_maintenance!(boot: boot)).to be(false)
    config[:trace_store] = :local
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    expect(described_class.bind_maintenance!(boot: boot)).to be(false)
    expect(described_class.last_maintenance_summary(**boot)).to be_nil
  end

  it 'never credits an empty, deferred, explicit, injected or unscheduled run' do
    described_class.bind_maintenance!(boot: boot)
    runner.decay_cycle(scheduled: true)
    seed
    runner.decay_cycle(maintenance: false, scheduled: true)
    client.decay_cycle
    store = store_class.new(partition_id: 'active')
    runner.decay_cycle(store: store, scheduled: true)
    Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store).decay_cycle(scheduled: true)
    expect(described_class.last_maintenance_summary(**boot)).to be_nil
  end

  it 'discards a partial page if another writer marks a candidate unresolved during selection' do
    id = seed
    seed
    old = rows.where(trace_id: id).get(:last_decayed)
    described_class.bind_maintenance!(boot: boot)
    allow(store_class).to receive(:new).and_wrap_original do |constructor, **args|
      constructor.call(**args).tap do
        rows.where(trace_id: id).update(unresolved: true) if args.dig(:selection, :public_decay)
      end
    end
    runner.decay_cycle(scheduled: true)
    expect(rows.where(trace_id: id).first).to include(unresolved: true, last_decayed: old)
    expect(described_class.last_maintenance_summary(**boot)).to be_nil
  end

  it 'discards an in-flight result on rebind, clears it at drain and refuses a changed configuration' do
    seed
    described_class.bind_maintenance!(boot: boot)
    replacement = boot.merge(generation: Object.new.freeze)
    allow(store_class).to receive(:new).and_wrap_original do |constructor, **args|
      constructor.call(**args).tap do |store|
        next unless args.dig(:selection, :public_decay)

        allow(store).to receive(:maintain_batch).and_wrap_original do |action, **options, &block|
          action.call(**options, &block).tap { described_class.bind_maintenance!(boot: replacement) }
        end
      end
    end

    runner.decay_cycle(scheduled: true)
    expect(described_class.last_maintenance_summary(**boot)).to be_nil
    expect(described_class.last_maintenance_summary(**replacement)).to be_nil
    runner.decay_cycle(scheduled: true)
    expect(described_class.last_maintenance_summary(**replacement)).to include(total: 1)
    config[:tenant_id] = 'elsewhere'
    expect(described_class.last_maintenance_summary(**replacement)).to be_nil
    expect(described_class.bind_maintenance!(boot: nil)).to be(false)
    config[:tenant_id] = nil
    expect(described_class.last_maintenance_summary(**replacement)).to be_nil
  end

  context 'when a client opens its store before local storage connects' do
    before do
      allow(described_class).to receive_messages(shared_sql_adapter?: false, cache_connected?: false)
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    end

    it 'charges protected default slots without starving a previously serviced SQLite host' do
      config[:trace][:local_batch_size] = 1
      seed(agent_id: nil, unresolved: true)
      allow(Legion::Data::Local).to receive(:connected?).and_return(true)
      seed
      seed
      expect(described_class.bind_maintenance!(boot: boot)).to be(true)
      2.times do
        expect(runner.decay_cycle(scheduled: true)).to include(examined: 1, total: 0)
        expect(described_class.last_maintenance_summary).to be_nil
        expect(runner.decay_cycle(scheduled: true)).to include(deferred: true, reason: :batch_limit)
      end
      expect(described_class.last_maintenance_summary(**boot)).to include(total: 1, more: false)
    end

    it 'keeps the early default in memory and measures only the separately bound SQLite page' do
      original = client.store
      legacy = Array.new(3) { seed(agent_id: nil) }
      expect(original.bound_to?(database: nil)).to be(true)
      allow(Legion::Data::Local).to receive(:connected?).and_return(true)
      id = seed
      expect(described_class.bind_maintenance!(boot: boot)).to be(true)
      expect(runner.decay_cycle(scheduled: true)).to include(total: 2, remaining: 2, more: true)
      expect(described_class.last_maintenance_summary(**boot)).to be_nil
      expect(runner.decay_cycle(scheduled: true)).to include(total: 1, remaining: 1, more: false)
      expect(described_class.last_maintenance_summary(**boot)).to include(total: 1, decayed: 1, pruned: 0)
      expect(client.store).to equal(original)
      expect(original.all_traces.map { |row| row[:trace_id] }).to match_array(legacy)
      expect(rows.select_map(:trace_id)).to eq([id])

      replacement = boot.merge(generation: Object.new.freeze)
      described_class.bind_maintenance!(boot: replacement)
      expect(described_class.last_maintenance_summary(**boot)).to be_nil
      expect(described_class.last_maintenance_summary(**replacement)).to be_nil
      runner.decay_cycle(scheduled: true)
      expect(described_class.last_maintenance_summary(**replacement)).to include(total: 1)
      expect(described_class.last_maintenance_summary(**boot)).to be_nil
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
      expect(described_class.last_maintenance_summary(**replacement)).to be_nil
    end

    it 'never credits a memory-only store to a SQLite partition with the same agent ID' do
      config[:agent_id] = boot[:agent_id]
      original = client.store
      legacy = seed(agent_id: nil)
      allow(Legion::Data::Local).to receive(:connected?).and_return(true)
      id = seed
      before = rows.where(trace_id: id).first
      described_class.bind_maintenance!(boot: boot)
      result = runner.decay_cycle(scheduled: true)
      expect(described_class.last_maintenance_summary(agent_id: boot[:agent_id])).to eq(result)
      expect(described_class.last_maintenance_summary(**boot)).to be_nil
      expect(client.store).to equal(original)
      expect(original.bound_to?(database: nil)).to be(true)
      expect(original.trace(trace_id: legacy)).to include(trace_id: legacy)
      expect(rows.all).to eq([before])
    end
  end

  context 'after SQLite reconnects' do
    around do |example|
      Dir.mktmpdir('memory-hosted-') do |directory|
        @path = File.join(directory, 'memory.sqlite')
        example.run
      end
    end

    let(:db) { Sequel.sqlite(@path) }

    it 'requires a fresh binding on the new handle even when the path and agent match' do
      seed
      described_class.bind_maintenance!(boot: boot)
      expect(described_class.bound_agent_id).to eq('active')
      runner.decay_cycle(scheduled: true)
      expect(described_class.last_maintenance_summary(**boot)).to include(total: 1)
      db.disconnect
      replacement = Sequel.sqlite(@path)
      allow(Legion::Data::Local).to receive(:connection).and_return(replacement)
      expect(described_class.bound_agent_id).to be_nil
      expect(described_class.last_maintenance_summary(**boot)).to be_nil
      runner.decay_cycle(scheduled: true)
      expect(described_class.last_maintenance_summary(**boot)).to be_nil
      described_class.bind_maintenance!(boot: boot)
      expect(described_class.bound_agent_id).to eq('active')
      expect(described_class.last_maintenance_summary(**boot)).to be_nil
      runner.decay_cycle(scheduled: true)
      expect(described_class.last_maintenance_summary(**boot)).to include(total: 1)
    ensure
      replacement&.disconnect
    end
  end
end
