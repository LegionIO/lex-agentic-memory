# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/memory/trace/helpers/snapshot'
require 'tmpdir'
require 'msgpack'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot do
  let(:tmpdir) { Dir.mktmpdir('legion-snapshot-test') }
  let(:agent_id) { 'test-agent' }

  before do
    allow(described_class).to receive(:snapshot_dir) do |aid|
      File.join(tmpdir, aid.to_s)
    end
    Legion::Extensions::Agentic::Memory::Trace.reset_store!
  end

  after do
    FileUtils.rm_rf(tmpdir)
  end

  describe '.save_snapshot' do
    it 'omits older tagged records even if returned by a shared backend' do
      shared = double('shared store', all_traces: [{ domain_tags: ['owner:person'] }, { domain_tags: ['partner:person'] }, { domain_tags: ['public'] }])
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:shared_store).and_return(shared)

      state = described_class.send(:gather_state, agent_id)
      expect(state[:memory_traces]).to eq([{ domain_tags: ['public'] }])
    end

    it 'omits nested principal or session data even when a backend supplies string keys' do
      public_row = { content_payload: { summary: 'public' } }
      traces = [
        public_row,
        { content_payload: { nested: [{ 'principal_id' => 'private' }] } },
        { content: { data: { self_session: 'private' } } }
      ]
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:shared_store).and_return(double(all_traces: traces))
      expect(described_class.send(:gather_state, agent_id)[:memory_traces]).to eq([public_row])
    end

    it 'creates a snapshot file' do
      result = described_class.save_snapshot(agent_id: agent_id)
      expect(result[:success]).to be true
      expect(result[:path]).to end_with('.snapshot')
      expect(File.exist?(result[:path])).to be true
    end

    it 'creates a non-empty file' do
      result = described_class.save_snapshot(agent_id: agent_id)
      expect(File.size(result[:path])).to be > 64
    end

    it 'keeps the prior recovery image if publishing the next one fails' do
      first = described_class.save_snapshot(agent_id: agent_id).fetch(:path)
      allow(File).to receive(:rename).and_raise(IOError, 'interrupted checkpoint')
      expect(described_class.save_snapshot(agent_id: agent_id)).to include(success: false, reason: :storage_error)
      expect(Dir.children(File.dirname(first))).to eq([File.basename(first)])
      expect(described_class.restore_snapshot(agent_id: agent_id)).to include(success: true)
    end
  end

  describe '.restore_snapshot' do
    it 'rejects a signed snapshot from another agent' do
      saved = described_class.save_snapshot(agent_id: agent_id)
      allow(described_class).to receive(:latest_snapshot_path).and_return(saved[:path])
      expect(described_class.restore_snapshot(agent_id: 'another-agent')).to include(success: false, reason: :agent_mismatch)
    end

    it 'rejects legacy snapshots that could revive an erased private trace' do
      state = { agent_id: agent_id, memory_traces: [{ domain_tags: ['partner:person'] }] }
      allow(described_class).to receive(:gather_state).and_return(state)
      described_class.save_snapshot(agent_id: agent_id)
      expect(described_class.restore_snapshot(agent_id: agent_id)).to include(success: false, reason: :private_trace)
    end

    it 'restores standalone personality and reflection data using explicit keywords' do
      provider = Module.new
      stub_const('Legion::Extensions::Agentic::Self', provider)
      allow(provider).to receive(:personality_snapshot).and_return(style: 'brief')
      allow(provider).to receive(:reflection_snapshot).and_return(['review'])
      expect(provider).to receive(:restore_personality).with(data: { style: 'brief' }).and_return(true)
      expect(provider).to receive(:restore_reflections).with(data: ['review']).and_return(true)
      described_class.save_snapshot(agent_id: agent_id)
      expect(described_class.restore_snapshot(agent_id: agent_id)).to include(success: true)
    end

    it 'propagates a programmer error from a collaborator' do
      described_class.save_snapshot(agent_id: agent_id)
      allow(described_class).to receive(:distribute_state).and_raise(ArgumentError, 'incorrect call')
      expect { described_class.restore_snapshot(agent_id: agent_id) }.to raise_error(ArgumentError, 'incorrect call')
    end

    it 'reports a malformed snapshot without publishing its bytes' do
      result = described_class.save_snapshot(agent_id: agent_id)
      File.binwrite(result[:path], described_class.send(:sign_data, "\xc1".b, agent_id))
      expect(described_class).to receive(:handle_exception) do |error, level:, operation:|
        expect(error).to be_a(Legion::Extensions::Agentic::Memory::Trace::StorageError)
        expect(error.cause).to be_nil
        expect(level).to eq(:warn)
        expect(operation).to eq(:memory_snapshot_restore)
      end
      expect(described_class.restore_snapshot(agent_id: agent_id)).to include(success: false, reason: :error)
    end

    it 'restores from latest snapshot' do
      described_class.save_snapshot(agent_id: agent_id)
      result = described_class.restore_snapshot(agent_id: agent_id)
      expect(result[:success]).to be true
      expect(result[:agent_id]).to eq(agent_id)
    end

    it 'returns no_snapshot when none exists' do
      result = described_class.restore_snapshot(agent_id: 'nonexistent')
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:no_snapshot)
    end

    it 'detects tampered snapshot' do
      save_result = described_class.save_snapshot(agent_id: agent_id)
      data = File.binread(save_result[:path])
      data[0] = (data[0].ord ^ 0xFF).chr
      File.binwrite(save_result[:path], data)

      result = described_class.restore_snapshot(agent_id: agent_id)
      expect(result[:success]).to be false
    end
  end

  describe '.list_snapshots' do
    it 'lists saved snapshots' do
      described_class.save_snapshot(agent_id: agent_id)
      described_class.save_snapshot(agent_id: agent_id)
      result = described_class.list_snapshots(agent_id: agent_id)
      expect(result[:success]).to be true
      expect(result[:snapshots].size).to eq(2)
    end

    it 'returns empty list when no snapshots exist' do
      result = described_class.list_snapshots(agent_id: 'no-such-agent')
      expect(result[:snapshots]).to be_empty
    end
  end

  describe '.prune_snapshots' do
    it 'honors the configured retention count when saving snapshots' do
      allow(Legion::Settings).to receive(:[]).and_call_original
      config = Legion::Extensions::Agentic::Memory.default_settings
      config[:snapshot][:max_count] = 2
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
      3.times { described_class.save_snapshot(agent_id: agent_id) }
      expect(described_class.list_snapshots(agent_id: agent_id)[:snapshots].size).to eq(2)
    end

    it 'removes excess snapshots keeping newest' do
      15.times { described_class.save_snapshot(agent_id: agent_id) }
      result = described_class.prune_snapshots(agent_id: agent_id, max_count: 5)
      expect(result[:pruned]).to eq(5)

      list = described_class.list_snapshots(agent_id: agent_id)
      expect(list[:snapshots].size).to eq(5)
    end
  end
end
