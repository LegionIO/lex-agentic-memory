# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/memory/trace/shared_sql_context'
require 'legion/extensions/agentic/memory/trace/persistent_store'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::PersistentStore do
  let(:store) { described_class.new(agent_id: 'test-agent') }

  describe 'shared Data models' do
    include_context 'with shared memory SQL'

    it 'uses current read and write defaults without masking explicit zero values' do
      values = { default_limit: 1, default_confidence: 0.6, min_confidence: 0.5 }
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { persistent_store: values } } }) do
        store.write(trace_type: :semantic, content: 'first')
        store.write(trace_type: :semantic, content: 'zero', confidence: 0)
        store.write(trace_type: :semantic, content: 'last')
        expect(store.read.size).to eq(1)
        expect(store.read(limit: 5).map { |row| row[:confidence] }).to eq([0.6, 0.6])
        expect(store.read(limit: 5, min_confidence: 0).size).to eq(3)
        expect(store.read(limit: 0)).to be_empty
      end
      expect(store.read.size).to eq(3)
    end

    it 'isolates legacy records by agent and tenant without evicting identified traces' do
      mine = described_class.new(agent_id: 'first', tenant_id: 'one')
      other = described_class.new(agent_id: 'first', tenant_id: 'two')
      another = described_class.new(agent_id: 'second', tenant_id: 'one')
      id = mine.write(trace_type: :semantic, content: { note: 'example' }, confidence: 0.4)
      other.write(trace_type: :semantic, content: 'other')
      another.write(trace_type: :semantic, content: 'another')
      Legion::Data::Model::Memory::Trace.insert(agent_id: 'first', tenant_id: 'one', trace_id: 'identified', trace_type: 'semantic', content: 'skip')
      expect(mine.touch(id)).to eq(1)
      expect(other.touch(id)).to eq(0)
      expect(mine.count).to eq(1)
      expect(mine.read(trace_type: :semantic, min_confidence: 0.3)).to contain_exactly(include(id: id))
      expect(mine.total_bytes).to eq(Legion::JSON.dump({ note: 'example' }).bytesize)
      expect(mine.delete_lowest_confidence).to eq(1)
      expect(mine.delete_least_recently_used).to eq(0)
      expect(other.count).to eq(1)
      expect(another.count).to eq(1)
      expect(Legion::Data::Model::Memory::Trace.where(trace_id: 'identified').count).to eq(1)
    end
  end

  describe '#read' do
    it 'returns empty when db unavailable' do
      allow(store).to receive(:db_ready?).and_return(false)
      expect(store.read).to eq([])
    end
  end

  describe '#write' do
    it 'returns nil when db unavailable' do
      allow(store).to receive(:db_ready?).and_return(false)
      expect(store.write(trace_type: :episodic, content: 'test')).to be_nil
    end
  end

  describe '#count' do
    it 'returns 0 when db unavailable' do
      allow(store).to receive(:db_ready?).and_return(false)
      expect(store.count).to eq(0)
    end
  end

  describe '#total_bytes' do
    it 'returns 0 when db unavailable' do
      allow(store).to receive(:db_ready?).and_return(false)
      expect(store.total_bytes).to eq(0)
    end
  end

  describe '#delete_lowest_confidence' do
    it 'returns 0 when db unavailable' do
      allow(store).to receive(:db_ready?).and_return(false)
      expect(store.delete_lowest_confidence).to eq(0)
    end
  end

  describe '#delete_least_recently_used' do
    it 'returns 0 when db unavailable' do
      allow(store).to receive(:db_ready?).and_return(false)
      expect(store.delete_least_recently_used).to eq(0)
    end
  end
end
