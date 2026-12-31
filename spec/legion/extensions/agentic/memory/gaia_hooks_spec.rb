# frozen_string_literal: true

require 'spec_helper'
require 'concurrent/future'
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

  after do
    config[:enabled] = false
    described_class.checkpoint_after_drain
    described_class.bind_boot!(boot: nil)
  end

  let(:boot) { { agent_id: 'running', generation: Object.new.freeze }.freeze }

  def emit(name, **payload)
    listeners.fetch(name).call({ event: name, timestamp: Time.now, **payload })
  end

  private :emit

  it 'does not accept startup or shutdown authority from a global event bus' do
    expect(listeners.keys).not_to include('gaia.started', 'service.ready', 'service.shutting_down')
    expect(described_class.prepare_checkpoint).to be(false)
  end

  it 'returns before the standalone hook lock when a shutdown retries an outstanding checkpoint' do
    described_class.register_hooks(events: events)
    expect(described_class).not_to receive(:dispatch_hook)
    emit('service.shutting_down', checkpoint_deferred: true)
  end

  context 'with a host-approved boot' do
    let(:agent_id) { 'configured' }

    before do
      allow(described_class).to receive(:restore_snapshot).and_return(success: false, reason: :no_snapshot)
      allow(described_class).to receive(:save_snapshot).and_return(success: true)
    end

    it 'binds once on late attach and saves after the current boot is independently rechecked' do
      expect(described_class.bind_boot!(boot: nil)).to include(bound: false)
      expect(described_class).not_to have_received(:restore_snapshot)
      2.times { expect(described_class.bind_boot!(boot: boot.dup)).to include(success: true, bound: true) }
      expect(described_class).to have_received(:restore_snapshot).once.with(agent_id: 'running', runtime: true)
      expect(described_class.prepare_checkpoint(boot: boot.dup)).to be(true)
      expect(described_class).not_to have_received(:save_snapshot)
      2.times { expect(described_class.checkpoint_after_drain).to eq(success: true) }
      expect(described_class).to have_received(:save_snapshot).once.with(agent_id: 'running', runtime: true)
      expect(described_class.bind_boot!(boot: boot)).to include(bound: false, reason: :retired_boot)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
    end

    it 'never restores again after a pause and rebind of the same generation' do
      described_class.bind_boot!(boot: boot)
      described_class.bind_boot!(boot: nil)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
      expect(described_class.bind_boot!(boot: boot)).to include(bound: true, restored: false)
      expect(described_class).to have_received(:restore_snapshot).once
    end

    it 'recognizes a new generation for the same agent without needing a shutdown event' do
      described_class.bind_boot!(boot: boot)
      fresh = boot.merge(generation: Object.new.freeze)
      2.times { described_class.bind_boot!(boot: fresh) }
      expect(described_class).to have_received(:restore_snapshot).twice.with(agent_id: 'running', runtime: true)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
      expect(described_class.prepare_checkpoint(boot: fresh)).to be(true)
    end

    it 'does not treat serializable values, a bare agent or a mutable token as an active host' do
      [nil, 'generation', 10, {}.freeze, Object.new].each do |token|
        expect(described_class.bind_boot!(boot: boot.merge(generation: token))).to include(success: false, bound: false)
      end
      [nil, ' ', 'unknown', 'anonymous', 'default'].each do |id|
        expect(described_class.bind_boot!(boot: boot.merge(agent_id: id))).to include(success: false, bound: false)
      end
      expect(described_class.bind_boot!(boot: { agent_id: agent_id })).to include(bound: false)
      expect(described_class).not_to have_received(:restore_snapshot)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
    end

    it 'cannot transfer a generation to another agent' do
      described_class.bind_boot!(boot: boot)
      next_owner = boot.merge(agent_id: 'other')
      expect(described_class.prepare_checkpoint(boot: next_owner)).to be(false)
      expect(described_class.bind_boot!(boot: next_owner)).to include(success: false, reason: :agent_mismatch)
      expect(described_class.prepare_checkpoint(boot: next_owner)).to be(false)
      expect(described_class).to have_received(:restore_snapshot).once
    end

    it 'stays disabled until a trusted attachment and honors a later policy denial' do
      config[:enabled] = false
      expect(described_class.bind_boot!(boot: boot)).to include(bound: false)
      expect(described_class).not_to have_received(:restore_snapshot)
      config[:enabled] = true
      described_class.bind_boot!(boot: boot)
      expect(described_class.prepare_checkpoint).to be(false)
      expect(described_class.prepare_checkpoint(boot: nil)).to be(false)
      expect(described_class.checkpoint_after_drain).to include(success: true)
      expect(described_class).not_to have_received(:save_snapshot)
    end

    it 'keeps automatic save and automatic restore independently configurable' do
      config[:auto_restore_on_boot] = false
      expect(described_class.bind_boot!(boot: boot)).to include(bound: true, restored: false)
      expect(described_class).not_to have_received(:restore_snapshot)
      config[:auto_save_on_shutdown] = false
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
      config[:auto_save_on_shutdown] = true
      expect(described_class.prepare_checkpoint(boot: boot)).to be(true)
    end

    it 'does not save over corrupt or unreadable recovery state' do
      allow(described_class).to receive(:restore_snapshot).and_return(success: false, reason: :invalid_signature)
      expect(described_class.bind_boot!(boot: boot)).to include(success: false, bound: false, reason: :invalid_signature)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
    end

    it 'retries a missing restore or save acknowledgment before advancing the boot' do
      allow(described_class).to receive(:restore_snapshot).and_return(nil, { success: true })
      expect(described_class.bind_boot!(boot: boot)).to include(success: false, bound: false, reason: :restore_not_acknowledged)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
      expect(described_class.bind_boot!(boot: boot)).to include(success: true, bound: true, restored: true)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(true)
      allow(described_class).to receive(:save_snapshot).and_return(nil, { success: true })
      expect(described_class.checkpoint_after_drain).to include(success: false, reason: :checkpoint_not_acknowledged)
      expect(described_class.bind_boot!(boot: nil)).to include(reason: :checkpoint_pending)
      expect(described_class.checkpoint_after_drain).to include(success: true)
      expect(described_class).to have_received(:save_snapshot).twice
    end

    it 'detaches legacy callbacks so an old signal cannot bind, clear or save a managed boot' do
      described_class.register_hooks(events: events)
      start = listeners.fetch('gaia.started')
      stop = listeners.fetch('service.shutting_down')
      described_class.bind_boot!(boot: boot)
      start.call({ agent_id: 'other' })
      stop.call({})
      expect(described_class.register_hooks(events: events)).to be(false)
      expect(described_class).not_to have_received(:save_snapshot)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(true)
      expect(described_class).to have_received(:restore_snapshot).once.with(agent_id: 'running', runtime: true)
    end

    it 'retains only the prepared boot through a failed save and retries after host shutdown' do
      described_class.bind_boot!(boot: boot)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(true)
      expect(described_class).to receive(:save_snapshot).with(agent_id: 'running', runtime: true)
                                                        .twice.and_return({ success: false, reason: :storage_error }, { success: true })
      expect(described_class.checkpoint_after_drain).to include(success: false, reason: :storage_error)
      expect(described_class.prepare_checkpoint(boot: nil)).to be(true)
      expect(described_class.bind_boot!(boot: nil)).to include(reason: :checkpoint_pending)
      expect(described_class.bind_boot!(boot: boot.merge(generation: Object.new.freeze))).to include(reason: :checkpoint_pending)
      expect(described_class.register_hooks(events: events)).to be(false)
      2.times { expect(described_class.checkpoint_after_drain).to include(success: true) }
    end

    it 'releases a pending checkpoint without saving if the operator disables it' do
      described_class.bind_boot!(boot: boot)
      expect(described_class.prepare_checkpoint(boot: boot)).to be(true)
      config[:enabled] = false
      expect(described_class.checkpoint_after_drain).to include(success: true)
      config[:enabled] = true
      expect(described_class.prepare_checkpoint(boot: boot)).to be(false)
      expect(described_class).not_to have_received(:save_snapshot)
    end

    [{ success: true }, { success: false, reason: :invalid_signature }, nil, :programming_error].each do |outcome|
      it "retains the exact checkpoint during an unlocked restore returning #{outcome.inspect}" do
        worker = completed = observed = nil
        allow(described_class).to receive(:restore_snapshot) do
          worker = Concurrent::Future.execute do
            observed = [described_class.prepare_checkpoint(boot: boot), described_class.checkpoint_after_drain,
                        described_class.bind_boot!(boot: nil)]
          end
          completed = worker.wait!(2).complete?
          raise NoMethodError, 'invalid restore implementation' if outcome == :programming_error

          outcome
        end
        if outcome == :programming_error
          expect { described_class.bind_boot!(boot: boot) }.to raise_error(NoMethodError)
        else
          expect(described_class.bind_boot!(boot: boot)[:bound]).to eq(outcome == { success: true })
        end
        expect(worker.wait!(2).complete?).to be(true)
        expect(completed).to be(true)
        expect(observed).to match([true, include(success: false, reason: :lifecycle_busy), include(reason: :checkpoint_pending)])
        expect(described_class.bind_boot!(boot: nil)).to include(reason: :checkpoint_pending)
        expect(described_class.checkpoint_after_drain).to eq(success: true)
        expect(described_class).to have_received(:save_snapshot).exactly(outcome == { success: true } ? 1 : 0).times
        expect(described_class.bind_boot!(boot: boot)).to include(reason: :retired_boot)
      end
    end

    [{ success: true }, { success: false, reason: :storage_error }, nil, :programming_error].each do |outcome|
      it "preserves the pending boot during an unlocked save returning #{outcome.inspect}" do
        described_class.bind_boot!(boot: boot)
        expect(described_class.prepare_checkpoint(boot: boot)).to be(true)
        worker = completed = observed = nil
        allow(described_class).to receive(:save_snapshot) do
          expect(described_class.checkpoint_after_drain).to include(success: false, reason: :lifecycle_busy)
          worker = Concurrent::Future.execute do
            observed = [described_class.prepare_checkpoint, described_class.checkpoint_after_drain,
                        described_class.bind_boot!(boot: nil), described_class.register_hooks(events: events)]
          end
          completed = worker.wait!(2).complete?
          raise NoMethodError, 'invalid save implementation' if outcome == :programming_error

          outcome
        end
        if outcome == :programming_error
          expect { described_class.checkpoint_after_drain }.to raise_error(NoMethodError)
          result = { success: false }
        else
          result = described_class.checkpoint_after_drain
        end
        expect(worker.wait!(2).complete?).to be(true)
        expect(completed).to be(true)
        expect(observed).to match([true, include(success: false, reason: :lifecycle_busy), include(reason: :checkpoint_pending), false])
        expect(result[:success]).to eq(outcome == { success: true })
        unless result[:success]
          expect(described_class.bind_boot!(boot: nil)).to include(reason: :checkpoint_pending)
          allow(described_class).to receive(:save_snapshot).and_return(success: true)
          expect(described_class.checkpoint_after_drain).to eq(success: true)
        end
        expect(described_class.checkpoint_after_drain).to eq(success: true)
        expect(described_class).to have_received(:save_snapshot).exactly(result[:success] ? 1 : 2).times
      end
    end
  end

  context 'with an explicitly registered standalone event bus' do
    let(:agent_id) { 'configured' }

    before do
      described_class.register_hooks(events: events)
      allow(described_class).to receive(:restore_snapshot).and_return(success: false, reason: :no_snapshot)
      allow(described_class).to receive(:save_snapshot).and_return(success: true)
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

    it 'retains a checkpoint prepared during an unlocked standalone save for the final post-drain write' do
      emit('gaia.started', agent_id: 'event-agent')
      worker = completed = observed = nil
      allow(described_class).to receive(:save_snapshot) do
        worker = Concurrent::Future.execute { observed = [described_class.prepare_checkpoint, described_class.checkpoint_after_drain] }
        completed = worker.wait!(2).complete?
        { success: true }
      end
      expect(emit('service.shutting_down')).to include(success: true)
      expect(worker.wait!(2).complete?).to be(true)
      expect(completed).to be(true)
      expect(observed).to match([true, include(success: false, reason: :lifecycle_busy)])
      expect(described_class.bind_boot!(boot: nil)).to include(reason: :checkpoint_pending)
      allow(described_class).to receive(:save_snapshot).and_return(success: true)
      expect(described_class.checkpoint_after_drain).to eq(success: true)
      expect(described_class.checkpoint_after_drain).to eq(success: true)
      expect(described_class).to have_received(:save_snapshot).twice.with(agent_id: 'event-agent', runtime: true)
    end
  end

  it 'clears a previous binding when a later boot is anonymous, missing, blank or default' do
    allow(described_class).to receive(:restore_snapshot).and_return(success: false, reason: :no_snapshot)
    allow(described_class).to receive(:save_snapshot)
    described_class.register_hooks(events: events)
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
        current = boot.merge(agent_id: 'active')
        expect(described_class.bind_boot!(boot: current)).to include(success: true, bound: true)
        client.store_trace(agent_id: 'active', type: :semantic, content_payload: 'first')
        expect(described_class.prepare_checkpoint(boot: current)).to be(true)
        expect(listeners).not_to have_key('service.shutting_down') if path == :shutdown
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

      described_class.register_hooks(events: events)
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

      expect(described_class.bind_boot!(boot: boot)).to include(success: true, bound: true, restored: true)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).select_map(:content)).to eq(['safe'])
      expect(client.retrieve_by_type(agent_id: 'running', identity: 'person', type: :episodic)).to include(count: 0)
    end

    it 'never restores stale snapshots over live data or unscoped session payloads' do
      described_class.register_hooks(events: events)
      emit('gaia.started', agent_id: 'mind')
      saved = emit('service.shutting_down')
      client.store_trace(agent_id: 'mind', type: :semantic, content_payload: 'newer')
      expect(emit('gaia.started', agent_id: 'mind')).to include(reason: :existing_state)
      expect(client.retrieve_by_type(agent_id: 'mind', type: :semantic)[:count]).to eq(1)

      unsafe = { agent_id: 'mind', schema_version: 1, memory_traces: [], personality_state: { scope: { person: 'private' } } }
      { 1 => :unsupported_schema, Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot::SCHEMA_VERSION => :unscoped_state }.each do |schema, reason|
        described_class.register_hooks(events: events)
        packed = MessagePack.pack(unsafe.merge(schema_version: schema))
        File.binwrite(saved[:path], described_class.send(:sign_data, packed, 'mind'))
        expect(emit('gaia.started', agent_id: 'mind')).to include(success: false, reason: reason)
        expect(emit('service.shutting_down')).to be_nil
        expect(described_class.list_snapshots(agent_id: 'mind', runtime: true)[:snapshots].size).to eq(1)
      end
    end

    it 'does not fall back to a shared backend on missing local storage' do
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
      expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:shared_store)
      described_class.register_hooks(events: events)
      emit('gaia.started', agent_id: 'mind')
      expect(emit('service.shutting_down')).to include(success: false, reason: :local_store_unavailable)
      expect(Dir.children(config[:directory])).to be_empty
    end
  end
end
