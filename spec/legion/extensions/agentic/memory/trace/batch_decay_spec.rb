# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/memory/trace/shared_sql_context'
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
    include_context 'with shared memory SQL'

    it 'uses the configured confidence floor and rate, preserving one-call overrides' do
      rows = Legion::Data::Model::Memory::Trace
      rows.insert(trace_type: 'episodic', content: 'trace', agent_id: 'first', confidence: 0.2)
      rows.insert(trace_type: 'episodic', content: 'trace', agent_id: 'first', confidence: 0.8)
      rows.insert(trace_type: 'episodic', content: 'trace', agent_id: 'second', confidence: 0.2)
      rows.insert(trace_type: 'firmware', content: 'permanent', agent_id: 'first', confidence: 0.1)
      rows.insert(trace_type: 'episodic', content: 'foreign', tenant_id: 'other', agent_id: 'first', confidence: 0.1)
      allow(Legion::Settings).to receive(:[]).and_call_original
      config = Legion::Extensions::Agentic::Memory.default_settings
      config[:batch_decay].merge!(rate: 0.5, min_confidence: 0.25)
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
      expect(described_class.apply!(agent_id: 'first')).to eq(updated: 1, evicted: 1)
      expect(rows.where(agent_id: 'first', tenant_id: nil, trace_type: 'episodic').get(:confidence)).to eq(0.4)
      expect(rows.where(agent_id: 'second').get(:confidence)).to eq(0.2)
      expect(rows.where(trace_type: 'firmware').get(:confidence)).to eq(0.1)
      expect(rows.where(tenant_id: 'other').get(:confidence)).to eq(0.1)
      expect(described_class.apply!(agent_id: 'first', rate: 1)).to eq(updated: 1, evicted: 0)
      expect(rows.where(agent_id: 'first', tenant_id: nil, trace_type: 'episodic').get(:confidence)).to eq(0.4)
    end

    it 'has sensible rate' do
      expect(Legion::Extensions::Agentic::Memory.settings[:batch_decay][:rate]).to eq(0.999)
      expect(Legion::Extensions::Agentic::Memory.settings[:batch_decay][:min_confidence]).to eq(0.01)
    end

    it 'specifies interval in hours' do
      expect(Legion::Extensions::Agentic::Memory.settings[:batch_decay][:interval_hours]).to eq(1)
    end
  end
end
