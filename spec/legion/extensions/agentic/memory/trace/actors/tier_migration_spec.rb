# frozen_string_literal: true

# Stub the framework actor base class since legionio gem is not available in test
module Legion
  module Extensions
    module Actors
      class Every # rubocop:disable Lint/EmptyClass
      end
    end
  end
end

# Intercept the require in the actor file so it doesn't fail
$LOADED_FEATURES << 'legion/extensions/actors/every'

require 'legion/extensions/agentic/memory/trace/actors/tier_migration'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Actor::TierMigration do
  subject(:actor) { described_class.new }

  describe '#runner_class' do
    it 'returns the Consolidation module' do
      expect(actor.runner_class).to eq(Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation)
    end
  end

  describe '#runner_function' do
    it 'returns migrate_tier' do
      expect(actor.runner_function).to eq('migrate_tier')
    end
  end

  it 'requests a single scheduled maintenance page' do
    expect(actor.args).to eq(scheduled: true)
  end

  describe '#time' do
    it 'returns 300 seconds' do
      expect(actor.time).to eq(300)
    end

    it 'honors the tier migration interval while leaving quota settings alone' do
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { trace: { tier_migration_interval: 120 } } } }) do
        expect(actor.time(request: :extra)).to eq(120)
        expect(Legion::Extensions::Agentic::Memory.settings[:quota][:interval_seconds]).to eq(300)
      end
      expect(actor.time).to eq(300)
    end
  end

  describe '#run_now?' do
    it 'returns false' do
      expect(actor.run_now?).to be false
    end
  end

  describe '#use_runner?' do
    it 'returns false' do
      expect(actor.use_runner?).to be false
    end
  end

  describe '#check_subtask?' do
    it 'returns false' do
      expect(actor.check_subtask?).to be false
    end
  end

  describe '#generate_task?' do
    it 'returns false' do
      expect(actor.generate_task?).to be false
    end
  end
end
