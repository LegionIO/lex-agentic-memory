# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/archaeology/actors/decay'
require 'legion/extensions/agentic/memory/compression/actors/maintenance'
require 'legion/extensions/agentic/memory/echo/actors/decay'
require 'legion/extensions/agentic/memory/echo_chamber/actors/decay'
require 'legion/extensions/agentic/memory/episodic/actors/decay'
require 'legion/extensions/agentic/memory/immune_memory/actors/decay'
require 'legion/extensions/agentic/memory/nostalgia/actors/maintenance'
require 'legion/extensions/agentic/memory/palimpsest/actors/decay'
require 'legion/extensions/agentic/memory/reserve/actors/maintenance'
require 'legion/extensions/agentic/memory/semantic/actors/decay'
require 'legion/extensions/agentic/memory/semantic_priming/actors/decay'
require 'legion/extensions/agentic/memory/semantic_satiation/actors/recovery'
require 'legion/extensions/agentic/memory/source_monitoring/actors/decay'

RSpec.describe Legion::Extensions::Agentic::Memory, 'maintenance intervals' do
  invalid_values = [0, -1, 1.5, nil, false, '60'].freeze

  {
    archaeology:        [described_class::Archaeology::Actor::Decay, 120],
    compression:        [described_class::Compression::Actor::Maintenance, 300],
    echo:               [described_class::Echo::Actor::Decay, 60],
    echo_chamber:       [described_class::EchoChamber::Actor::Decay, 60],
    episodic:           [described_class::Episodic::Actor::Decay, 15],
    immune_memory:      [described_class::ImmuneMemory::Actor::Decay, 60],
    nostalgia:          [described_class::Nostalgia::Actor::Maintenance, 120],
    palimpsest:         [described_class::Palimpsest::Actor::Decay, 60],
    reserve:            [described_class::Reserve::Actor::Maintenance, 60],
    semantic:           [described_class::Semantic::Actor::Decay, 300],
    semantic_priming:   [described_class::SemanticPriming::Actor::Decay, 30],
    semantic_satiation: [described_class::SemanticSatiation::Actor::Recovery, 60],
    source_monitoring:  [described_class::SourceMonitoring::Actor::Decay, 60]
  }.each do |component, (actor_class, seconds)|
    describe component.to_s do
      subject(:actor) { actor_class.allocate }

      it 'reads the configured interval when the host builds the timer and retains the previous default' do
        expect(actor.time).to eq(seconds)
        Legion::Settings.with_overlay(extensions: { agentic: { memory: { interval_seconds: { component => 17 } } } }) do
          expect(actor.time).to eq(17)
        end
        expect(actor.time).to eq(seconds)
      end

      it 'rejects invalid schedules before starting the timer' do
        invalid_values.each do |invalid|
          Legion::Settings.with_overlay(extensions: { agentic: { memory: { interval_seconds: { component => invalid } } } }) do
            expect { actor.time }.to raise_error(ArgumentError, /interval_seconds\.#{component}/)
          end
        end
      end
    end
  end
end
