# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/memory/trace/persistent_store'
require 'legion/extensions/agentic/memory/trace/batch_decay'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::BatchDecay do
  describe '.apply!' do
    it 'returns zeros when db unavailable' do
      allow(described_class).to receive(:db_ready?).and_return(false)
      result = described_class.apply!
      expect(result).to eq({ updated: 0, evicted: 0 })
    end
  end

  describe 'batch_decay settings' do
    it 'uses the configured confidence floor and rate, preserving one-call overrides' do
      db = Sequel.sqlite
      db.create_table(:memory_traces) do
        String :agent_id
        Float :confidence
      end
      rows = db[:memory_traces]
      rows.insert(agent_id: 'first', confidence: 0.2)
      rows.insert(agent_id: 'first', confidence: 0.8)
      rows.insert(agent_id: 'second', confidence: 0.2)
      allow(Legion::Data).to receive(:connection).and_return(db)
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: { batch_decay: { rate: 0.5, min_confidence: 0.25 } } })
      expect(described_class.apply!(agent_id: 'first')).to eq(updated: 1, evicted: 1)
      expect(rows.where(agent_id: 'first').get(:confidence)).to eq(0.4)
      expect(rows.where(agent_id: 'second').get(:confidence)).to eq(0.2)
      expect(described_class.apply!(agent_id: 'first', rate: 1)).to eq(updated: 1, evicted: 0)
      expect(rows.where(agent_id: 'first').get(:confidence)).to eq(0.4)
    ensure
      db.disconnect
    end

    it 'has sensible rate' do
      expect(Legion::Extensions::Agentic::Memory::Helpers::Policy.batch_decay[:rate]).to eq(0.999)
      expect(Legion::Extensions::Agentic::Memory::Helpers::Policy.batch_decay[:min_confidence]).to eq(0.01)
    end

    it 'specifies interval in hours' do
      expect(Legion::Extensions::Agentic::Memory::Helpers::Policy.batch_decay[:interval_hours]).to eq(1)
    end
  end
end
