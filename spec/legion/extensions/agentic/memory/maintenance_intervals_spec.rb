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
    archaeology:        [Legion::Extensions::Agentic::Memory::Archaeology::Actor::Decay, 120],
    compression:        [Legion::Extensions::Agentic::Memory::Compression::Actor::Maintenance, 300],
    echo:               [Legion::Extensions::Agentic::Memory::Echo::Actor::Decay, 60],
    echo_chamber:       [Legion::Extensions::Agentic::Memory::EchoChamber::Actor::Decay, 60],
    episodic:           [Legion::Extensions::Agentic::Memory::Episodic::Actor::Decay, 15],
    immune_memory:      [Legion::Extensions::Agentic::Memory::ImmuneMemory::Actor::Decay, 60],
    nostalgia:          [Legion::Extensions::Agentic::Memory::Nostalgia::Actor::Maintenance, 120],
    palimpsest:         [Legion::Extensions::Agentic::Memory::Palimpsest::Actor::Decay, 60],
    reserve:            [Legion::Extensions::Agentic::Memory::Reserve::Actor::Maintenance, 60],
    semantic:           [Legion::Extensions::Agentic::Memory::Semantic::Actor::Decay, 300],
    semantic_priming:   [Legion::Extensions::Agentic::Memory::SemanticPriming::Actor::Decay, 30],
    semantic_satiation: [Legion::Extensions::Agentic::Memory::SemanticSatiation::Actor::Recovery, 60],
    source_monitoring:  [Legion::Extensions::Agentic::Memory::SourceMonitoring::Actor::Decay, 60]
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
