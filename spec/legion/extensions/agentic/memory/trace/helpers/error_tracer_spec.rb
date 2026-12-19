# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer do
  # Capture originals before any example runs so we can restore after each
  original_error = Legion::Logging.method(:error)
  original_fatal = Legion::Logging.method(:fatal)

  before do
    # Reset state between examples
    described_class.instance_variable_set(:@active, nil)
    described_class.instance_variable_set(:@recent, nil)
    described_class.instance_variable_set(:@recent_mutex, nil)
    described_class.instance_variable_set(:@runner, nil)
    described_class.instance_variable_set(:@write_queue, nil)
    old_worker = described_class.instance_variable_get(:@worker)
    old_worker&.kill
    described_class.instance_variable_set(:@worker, nil)
  end

  after do
    # Restore logging singleton methods to prevent cross-test side effects
    Legion::Logging.define_singleton_method(:error, &original_error)
    Legion::Logging.define_singleton_method(:fatal, &original_fatal)
    # Stop worker thread if still alive
    worker = described_class.instance_variable_get(:@worker)
    if worker&.alive?
      described_class.instance_variable_get(:@write_queue)&.push(:stop)
      worker.join(1)
    end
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
        emotional_valence:   Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer::FATAL_VALENCE,
        emotional_intensity: Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer::FATAL_INTENSITY
      )
    end

    it 'applies a changed debounce window to the next message' do
      live = { debounce_window: 60 }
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

      expect(store_dbl).to have_received(:flush).once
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
