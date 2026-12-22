# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer do
  before do
    stub_const('Legion::Logging::Hooks', Legion::Logging::Hooks.dup)
    Legion::Logging::Hooks.clear_hooks!
    described_class.instance_variable_set(:@hooks_registered, false)
    described_class.instance_variable_set(:@active, false)
    described_class.instance_variable_set(:@worker, nil)
  end

  after do
    described_class.shutdown if described_class.instance_variable_get(:@worker)
    described_class.instance_variable_set(:@active, false)
    described_class.instance_variable_set(:@hooks_registered, false)
  end

  describe '.setup' do
    it 'activates without raising' do
      expect { described_class.setup }.not_to raise_error
      expect(described_class.active?).to be true
    end

    it 'is idempotent' do
      described_class.setup
      described_class.setup
      expect(described_class.active?).to be true
    end

    it 'uses native logging hooks without overriding the logger or duplicating callbacks across restarts' do
      original = Legion::Logging.method(:error)
      described_class.setup
      described_class.shutdown
      described_class.setup
      expect(Legion::Logging.method(:error)).to eq(original)
      expect(described_class).to receive(:record_trace).once.with('test', :error)
      expect(described_class).to receive(:record_trace).once.with('fatal', :fatal)
      Legion::Logging::Hooks.fire(:error, 'test', {})
      Legion::Logging::Hooks.fire(:fatal, 'fatal', {})
      described_class.shutdown
      Legion::Logging::Hooks.fire(:error, 'inactive', {})
    end

    it 'starts a single background worker thread' do
      described_class.setup
      worker = described_class.instance_variable_get(:@worker)
      expect(worker).to be_a(Thread)
      expect(worker).to be_alive
    end
  end

  describe '.active?' do
    it 'returns false before setup' do
      expect(described_class.active?).to be false
    end

    it 'returns true after setup' do
      described_class.setup
      expect(described_class.active?).to be true
    end
  end

  describe 'record_trace (async dispatch via queue)' do
    let(:store_dbl) { double('store', flush: nil) }
    let(:runner_double) do
      dbl = double('runner')
      allow(dbl).to receive(:store_trace)
      allow(dbl).to receive(:default_store).and_return(store_dbl)
      dbl
    end
    let(:write_queue) { Queue.new }

    before do
      described_class.instance_variable_set(:@active, true)
      described_class.instance_variable_set(:@recent, {})
      described_class.instance_variable_set(:@recent_mutex, Mutex.new)
      described_class.instance_variable_set(:@runner, runner_double)
      described_class.instance_variable_set(:@write_queue, write_queue)
    end

    it 'enqueues a payload hash (fire-and-forget dispatch)' do
      described_class.send(:record_trace, 'something broke', :error)
      expect(write_queue.size).to eq(1)
      payload = write_queue.pop
      expect(payload).to be_a(Hash)
    end

    it 'enqueues a payload with expected keys' do
      described_class.send(:record_trace, '[mycomponent] disk full', :error)
      payload = write_queue.pop
      expect(payload).to include(
        type:            :episodic,
        content_payload: '[mycomponent] disk full',
        domain_tags:     %w[error mycomponent],
        unresolved:      true
      )
    end

    it 'uses fatal valence and intensity for :fatal level' do
      described_class.send(:record_trace, 'total meltdown', :fatal)
      payload = write_queue.pop
      expect(payload).to include(
        emotional_valence:   -0.8,
        emotional_intensity: 0.9,
        confidence:          0.9
      )
    end

    it 'reads the current error and fatal scores and honors a zero debounce window' do
      overrides = { fatal_intensity: 0.5, error_valence: 0, error_intensity: 0, confidence: 0, debounce_window: 0 }
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { error_tracer: overrides } } }) do
        2.times { described_class.send(:record_trace, 'repeat', :error) }
        described_class.send(:record_trace, 'fatal', :fatal)
      end
      expect(write_queue.size).to eq(3)
      2.times { expect(write_queue.pop).to include(emotional_intensity: 0, emotional_valence: 0, confidence: 0) }
      expect(write_queue.pop).to include(emotional_intensity: 0.5, emotional_valence: -0.8, confidence: 0)
    end

    it 'uses the configured number of characters to group repeated messages' do
      Legion::Settings.with_overlay(extensions: { agentic: { memory: { error_tracer: { debounce_prefix_length: 3 } } } }) do
        described_class.send(:record_trace, 'abc-one', :error)
        described_class.send(:record_trace, 'abc-two', :error)
        described_class.send(:record_trace, 'def-two', :error)
      end
      expect(write_queue.size).to eq(2)
    end

    it 'applies a changed debounce window to the next message' do
      live = Legion::Extensions::Agentic::Memory.default_settings[:error_tracer]
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: { error_tracer: live } })
      now = Time.utc(2026, 12, 19)
      allow(Time).to receive(:now).and_return(now)
      described_class.send(:record_trace, 'same', :error)
      allow(Time).to receive(:now).and_return(now + 2)
      described_class.send(:record_trace, 'same', :error)
      expect(write_queue.size).to eq(1)
      live[:debounce_window] = 1
      described_class.send(:record_trace, 'same', :error)
      expect(write_queue.size).to eq(2)
    end

    it 'does not enqueue (debounced) when same message is within the window' do
      described_class.send(:record_trace, 'repeated error', :error)
      described_class.send(:record_trace, 'repeated error', :error)
      expect(write_queue.size).to eq(1)
    end

    it 'returns nil for blank messages without raising' do
      expect(described_class.send(:record_trace, '', :error)).to be_nil
      expect(write_queue.size).to eq(0)
    end

    it 'does not propagate errors from store_trace' do
      allow(runner_double).to receive(:store_trace).and_raise(IOError, 'db down')
      expect(described_class).to receive(:handle_exception).with(
        an_instance_of(Legion::Extensions::Agentic::Memory::Trace::StorageError), level: :warn, operation: :memory_error_trace_write
      )
      described_class.send(:record_trace, 'store failure', :error)
      write_queue.push(:stop)

      expect { described_class.send(:drain_queue) }.not_to raise_error
      expect(runner_double).to have_received(:store_trace).once
      expect(write_queue).to be_empty
    end

    it 'the background worker calls store_trace with the enqueued payload' do
      described_class.send(:record_trace, '[mycomponent] disk full', :error)
      write_queue.push(:stop)
      described_class.send(:drain_queue)

      expect(runner_double).not_to have_received(:default_store)
      expect(runner_double).to have_received(:store_trace).with(
        hash_including(
          type:            :episodic,
          content_payload: '[mycomponent] disk full',
          domain_tags:     %w[error mycomponent],
          unresolved:      true
        )
      )
    end
  end
end
