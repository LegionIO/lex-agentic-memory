# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/memory/trace/helpers/snapshot'
require 'tmpdir'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot, 'GAIA snapshot hooks' do
  let(:listeners) { {} }
  let(:events) { Module.new }
  let(:config) { Legion::Extensions::Agentic::Memory.default_settings[:snapshot].merge(enabled: true) }
  let(:agent_id) { nil }
  let(:memory_settings) { Legion::Extensions::Agentic::Memory.default_settings.merge(agent_id: agent_id, snapshot: config) }

  before do
    stub_const('Legion::Events', events)
    allow(events).to receive(:on) { |name, &handler| listeners[name] = handler }
    allow(events).to receive(:off) { |name, handler| listeners.delete(name) if listeners[name] == handler }
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: memory_settings })
    load File.expand_path('../../../../../lib/legion/extensions/agentic/memory.rb', __dir__)
  end

  def emit(name, **payload)
    listeners.fetch(name).call({ event: name, timestamp: Time.now, **payload })
  end

  def install_runtime(status)
    runtime = Module.new
    stub_const('Legion::Gaia', runtime)
    allow(runtime).to receive(:started?) { status[:started] }
    allow(runtime).to receive(:router_mode?) { status[:mode] == :router }
    allow(runtime).to receive(:shutting_down?) { status[:shutting_down] }
    allow(runtime).to receive(:status) { status }
    allow(runtime).to receive(:agent_id) { status[:agent_id] }
    allow(runtime).to receive(:mind) { status[:mind] }
  end

  private :emit, :install_runtime

  let(:runtime_status) do
    { started: true, mode: :agent, persistence_ready: true, learning_ready: true, agent_id: 'running', mind: Object.new }
  end

  it 'returns before the hook lock when a shutdown retries an outstanding checkpoint' do
    expect(described_class).not_to receive(:dispatch_hook)
    emit('service.shutting_down', checkpoint_deferred: true)
  end

  it 'does not treat the optional settings namespace alone as a running agent' do
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:settings).and_return(enabled: true, learning: { enabled: true })
    expect(described_class).not_to receive(:restore_snapshot)
    expect(described_class).not_to receive(:save_snapshot)

    described_class.register_hooks(events: events)
    emit('gaia.started', agent_id: 'configured')
    emit('service.shutting_down')
  end

  it 'ignores the legacy host with startup methods but no scoped mind or learning policy' do
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:router_mode?).and_return(false)
    allow(Legion::Gaia).to receive(:shutting_down?).and_return(false)
    allow(Legion::Gaia).to receive(:settings).and_return(enabled: true)
    allow(Legion::Gaia).to receive(:status).and_return(started: true, mode: :agent)
    expect(described_class).not_to receive(:restore_snapshot)
    expect(described_class).not_to receive(:save_snapshot)

    described_class.register_hooks(events: events)
    emit('gaia.started', agent_id: 'legacy-agent')
    emit('service.shutting_down')
  end

  context 'when GAIA initializes before or during extension discovery' do
    let(:agent_id) { 'configured' }

    before do
      install_runtime(runtime_status)
      allow(described_class).to receive(:restore_snapshot)
      allow(described_class).to receive(:save_snapshot)
    end

    it 'binds the live owner once across discovery, late event delivery and hook re-registration' do
      described_class.register_hooks(events: events)
      emit('gaia.started', agent_id: 'running')
      described_class.register_hooks(events: events)
      emit('service.shutting_down')

      expect(described_class).to have_received(:restore_snapshot).once.with(agent_id: 'running', runtime: true)
      expect(described_class).to have_received(:save_snapshot).once.with(agent_id: 'running', runtime: true)
    end

    it 'waits for a real startup if the host has yet to finish hydration' do
      runtime_status[:persistence_ready] = false
      described_class.register_hooks(events: events)
      expect(described_class).not_to have_received(:restore_snapshot)

      runtime_status[:persistence_ready] = true
      emit('gaia.started', agent_id: 'running')
      expect(described_class).to have_received(:restore_snapshot).once.with(agent_id: 'running', runtime: true)
    end

    it 'recognizes a new boot of the same agent even when the service reload skips shutdown events' do
      described_class.register_hooks(events: events)
      runtime_status[:mind] = Object.new
      emit('gaia.started', agent_id: 'running')
      described_class.register_hooks(events: events)

      expect(described_class).to have_received(:restore_snapshot).twice.with(agent_id: 'running', runtime: true)
    end

    it 'ignores disabled, stopped, router, unready and anonymous hosts even with explicit configuration' do
      [
        { started: false }, { mode: :router }, { shutting_down: true }, { persistence_ready: false },
        { learning_ready: false }, { agent_id: nil }, { agent_id: 'unknown' }, { mind: nil }
      ].each do |overrides|
        current = runtime_status.dup
        runtime_status.merge!(overrides)
        described_class.register_hooks(events: events)
        emit('gaia.started', agent_id: 'configured')
        emit('service.shutting_down')
        runtime_status.replace(current)
      end
      runtime_status[:learning_ready] = false
      described_class.register_hooks(events: events)
      emit('gaia.started', agent_id: 'running')
      emit('service.shutting_down')
      expect(described_class).not_to have_received(:restore_snapshot)
      expect(described_class).not_to have_received(:save_snapshot)
    end

    it 'fails closed when an optional host omits the learning policy' do
      runtime_status.delete(:learning_ready)
      described_class.register_hooks(events: events)
      emit('gaia.started', agent_id: 'running')
      emit('service.shutting_down')
      expect(described_class).not_to have_received(:restore_snapshot)
      expect(described_class).not_to have_received(:save_snapshot)
    end

    it 'reads a live change to the host learning policy before saving' do
      described_class.register_hooks(events: events)
      expect(described_class).to have_received(:restore_snapshot).once
      runtime_status[:learning_ready] = false
      emit('service.shutting_down')
      expect(described_class).not_to have_received(:save_snapshot)
    end

    it 'does not save stale state after an unannounced runtime switch' do
      described_class.register_hooks(events: events)
      runtime_status[:agent_id] = 'new'
      expect(described_class.prepare_checkpoint).to be(false)
      emit('service.shutting_down')
      expect(described_class).not_to have_received(:save_snapshot)
    end

    it 'reconciles a late ready signal once and honors a pause before the drain' do
      runtime_status[:learning_ready] = false
      described_class.register_hooks(events: events)
      runtime_status[:learning_ready] = true
      2.times { emit('service.ready') }
      expect(described_class).to have_received(:restore_snapshot).once.with(agent_id: 'running', runtime: true)
      runtime_status[:learning_ready] = false
      expect(described_class.prepare_checkpoint).to be(false)
      expect(described_class.checkpoint_after_drain).to include(success: true)
      expect(described_class).not_to have_received(:save_snapshot)
    end

    it 'retries only the prepared boot after the runtime shuts down' do
      described_class.register_hooks(events: events)
      expect(described_class.prepare_checkpoint).to be(true)
      emit('service.shutting_down', checkpoint_deferred: true)
      runtime_status.clear
      expect(Legion::Gaia).not_to receive(:status)
      expect(Legion::Gaia).not_to receive(:agent_id)
      expect(Legion::Gaia).not_to receive(:mind)
      expect(described_class).to receive(:save_snapshot).with(agent_id: 'running', runtime: true)
                                                        .twice.and_return({ success: false, reason: :storage_error }, { success: true })
      expect(described_class.checkpoint_after_drain).to include(success: false, reason: :storage_error)
      expect(described_class.prepare_checkpoint).to be(true)
      expect(emit('gaia.started', agent_id: 'other')).to include(reason: :checkpoint_pending)
      2.times { expect(described_class.checkpoint_after_drain).to include(success: true) }
    end

    it 'releases a pending checkpoint without saving if the operator disables it' do
      described_class.register_hooks(events: events)
      expect(described_class.prepare_checkpoint).to be(true)
      config[:enabled] = false
      expect(described_class.checkpoint_after_drain).to include(success: true)
      config[:enabled] = true
      expect(described_class.prepare_checkpoint).to be(false)
      expect(described_class).not_to have_received(:save_snapshot)
    end
  end

  context 'when the agent is supplied at boot' do
    let(:agent_id) { 'configured' }

    before do
      allow(described_class).to receive(:restore_snapshot)
      allow(described_class).to receive(:save_snapshot)
    end

    it 'uses the memory snapshot switch without relying on another copy of host settings' do
      config[:enabled] = false
      emit('gaia.started', agent_id: 'event-agent')
      emit('service.shutting_down')
      expect(described_class).not_to have_received(:restore_snapshot)
      expect(described_class).not_to have_received(:save_snapshot)

      config[:enabled] = true
      emit('gaia.started', agent_id: 'event-agent')
      expect(described_class).to have_received(:restore_snapshot).with(agent_id: 'event-agent', runtime: true)
    end

    it 'tracks a switched runtime and consumes its binding on shutdown' do
      emit('gaia.started', agent_id: 'first')
      emit('gaia.started', agent_id: 'next')
      emit('service.shutting_down')
      emit('service.shutting_down')

      expect(described_class).to have_received(:restore_snapshot).with(agent_id: 'first', runtime: true).once
      expect(described_class).to have_received(:restore_snapshot).with(agent_id: 'next', runtime: true).once
      expect(described_class).to have_received(:save_snapshot).once.with(agent_id: 'next', runtime: true)
    end

    it 'honors explicit configuration when the event has no ID and restore is disabled' do
      config[:auto_restore_on_boot] = false
      emit('gaia.started')
      emit('service.shutting_down')

      expect(described_class).not_to have_received(:restore_snapshot)
      expect(described_class).to have_received(:save_snapshot).with(agent_id: 'configured', runtime: true)
    end

    it 'never saves on a mismatched shutdown or a fresh listener without a successful boot' do
      emit('gaia.started', agent_id: 'first')
      emit('service.shutting_down', agent_id: 'different')
      emit('gaia.started', agent_id: 'second')
      described_class.register_hooks(events: events)
      emit('service.shutting_down')

      expect(described_class).not_to have_received(:save_snapshot)
    end
  end

  it 'clears a previous binding when a later boot is anonymous, missing, blank or default' do
    allow(described_class).to receive(:restore_snapshot)
    allow(described_class).to receive(:save_snapshot)
    emit('gaia.started', agent_id: 'previous')
    [nil, ' ', 'default', 'anonymous', 'unknown'].each do |id|
      emit('gaia.started', agent_id: id)
      emit('service.shutting_down')
    end

    expect(described_class).to have_received(:restore_snapshot).once.with(agent_id: 'previous', runtime: true)
    expect(described_class).not_to have_received(:save_snapshot)
  end

  context 'with local storage' do
    include_context 'with local memory SQLite'

    around do |example|
      Dir.mktmpdir('memory-snapshots') do |dir|
        config[:directory] = dir
        example.run
      end
    end

    let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new }
    let(:unsafe_id) { '../untrusted/../../name' }

    %i[shutdown reload].each do |path|
      it "checkpoints the final public writes once on #{path}" do
        config[:enabled] = false
        load File.expand_path('../../../../../lib/legion/extensions/agentic/memory.rb', __dir__)
        config[:enabled] = true
        emit('gaia.started', agent_id: 'active')
        client.store_trace(agent_id: 'active', type: :semantic, content_payload: 'first')
        expect(described_class.prepare_checkpoint).to be(true)
        emit('service.shutting_down', checkpoint_deferred: true) if path == :shutdown
        expect(Dir.children(config[:directory])).to be_empty
        client.store_trace(agent_id: 'active', type: :semantic, content_payload: 'late')
        client.store_trace(agent_id: 'active', identity: 'person', type: :semantic, content_payload: 'private', domain_tags: ['owner:person'])
        client.store_trace(agent_id: 'other', type: :semantic, content_payload: 'foreign')
        2.times { expect(described_class.checkpoint_after_drain).to eq(success: true) }
        files = Dir.glob(File.join(config[:directory], '*', '*.snapshot'))
        expect(files.size).to eq(1)
        expect(File.stat(files.first).mode & 0o777).to eq(0o600)
        state = MessagePack.unpack(File.binread(files.first)[0..-65], symbolize_keys: true)
        expect(state[:memory_traces].map { |row| row[:content_payload] }).to contain_exactly('first', 'late')
      end
    end

    it 'uses a digest directory and restores only the same agent’s public records into an empty partition' do
      client.store_trace(agent_id: unsafe_id, type: :semantic, content_payload: { value: 'public' })
      client.store_trace(agent_id: unsafe_id, identity: 'human', type: :semantic,
                         domain_tags: ['owner:human'], content_payload: { value: 'private' })
      client.store_trace(agent_id: 'other', type: :semantic, content_payload: { value: 'other' })
      expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:shared_store)
      fake_self = Module.new
      stub_const('Legion::Extensions::Agentic::Self', fake_self)
      expect(fake_self).not_to receive(:personality_snapshot)
      expect(fake_self).not_to receive(:restore_personality)
      expect(fake_self).not_to receive(:session)

      emit('gaia.started', agent_id: unsafe_id)
      saved = emit('service.shutting_down')
      expect(saved[:success]).to be(true)
      expect(File.dirname(saved[:path])).to eq(File.join(config[:directory], Digest::SHA256.hexdigest(unsafe_id)))
      raw = File.binread(saved[:path])
      state = MessagePack.unpack(raw[0..-65], symbolize_keys: true)
      expect(state.keys).to contain_exactly(:schema_version, :timestamp, :agent_id, :memory_traces)
      expect(state[:memory_traces].map { |trace| trace[:content_payload][:value] }).to eq(['public'])

      Legion::Data::Model::Local::Memory::Trace.on(database: db).where(partition_id: unsafe_id).delete
      restored = emit('gaia.started', agent_id: unsafe_id)
      expect(restored[:success]).to be(true)
      expect(client.retrieve_by_type(agent_id: unsafe_id, type: :semantic)[:count]).to eq(1)
      expect(client.retrieve_by_type(agent_id: unsafe_id, identity: 'human', type: :semantic)[:count]).to eq(0)
      expect(client.retrieve_by_type(agent_id: 'other', type: :semantic)[:count]).to eq(1)
    end

    it 'restores a late-loaded host from only its matching public snapshot' do
      client.store_trace(agent_id: 'running', type: :semantic, content_payload: 'safe')
      client.store_trace(agent_id: 'running', identity: 'person', domain_tags: ['partner:person'],
                         type: :episodic, content_payload: 'private')
      expect(described_class.save_snapshot(agent_id: 'running', runtime: true)).to include(success: true)
      Legion::Data::Model::Local::Memory::Trace.on(database: db).delete

      install_runtime(runtime_status)
      described_class.register_hooks(events: events)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).select_map(:content)).to eq(['safe'])
      expect(client.retrieve_by_type(agent_id: 'running', identity: 'person', type: :episodic)).to include(count: 0)
    end

    it 'never restores stale snapshots over live data or unscoped session payloads' do
      emit('gaia.started', agent_id: 'mind')
      saved = emit('service.shutting_down')
      client.store_trace(agent_id: 'mind', type: :semantic, content_payload: 'newer')
      expect(emit('gaia.started', agent_id: 'mind')).to include(reason: :existing_state)
      expect(client.retrieve_by_type(agent_id: 'mind', type: :semantic)[:count]).to eq(1)

      unsafe = { agent_id: 'mind', schema_version: 1, memory_traces: [], personality_state: { scope: { person: 'private' } } }
      [1, Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot::SCHEMA_VERSION].each do |schema|
        packed = MessagePack.pack(unsafe.merge(schema_version: schema))
        File.binwrite(saved[:path], described_class.send(:sign_data, packed, 'mind'))
        expect(emit('gaia.started', agent_id: 'mind')).to include(success: false)
      end
    end

    it 'does not fall back to a shared backend on missing local storage' do
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
      expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:shared_store)
      emit('gaia.started', agent_id: 'mind')
      expect(emit('service.shutting_down')).to include(success: false, reason: :local_store_unavailable)
      expect(Dir.children(config[:directory])).to be_empty
    end
  end
end
