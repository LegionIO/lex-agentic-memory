# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/error_tracer'
require 'legion/extensions/agentic/memory/trace/helpers/snapshot'
require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'
require 'tmpdir'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer do
  include_context 'with local memory SQLite'

  let(:client) { Legion::Extensions::Agentic::Memory::Trace::Client.new }
  let(:config) { Legion::Extensions::Agentic::Memory.default_settings.merge(agent_id: 'agent-one') }
  let(:marker) { 'private synthetic text' }
  let(:event) do
    {
      message: marker, exception: { class: 'IOError', message: marker }, backtrace: [marker],
      lex: 'data', caller: { function: 'save_record', file: marker }, user: marker, context: { identity: marker }
    }
  end

  around do |example|
    Legion::Settings.with_overlay(extensions: { agentic: { memory: config } }) { example.run }
  end

  before do
    stub_const('Legion::Logging::Hooks', Legion::Logging::Hooks.dup)
    Legion::Logging::Hooks.clear_hooks!
    described_class.instance_variable_set(:@hooks_registered, false)
    described_class.setup
  end

  after do
    described_class.shutdown
    described_class.instance_variable_set(:@hooks_registered, false)
  end

  def report(level: :error, payload: event, **)
    Legion::Logging::Hooks.fire(level, marker, payload)
  end

  [false, true].each do |async|
    it "counts each native helper exception once with the dimensions supplied by the logger (async=#{async})" do
      # The async consumer runs outside the request overlay, under the host identity.
      described_class.shutdown
      config[:agent_id] = Legion::Extensions::Agentic::Memory.default_settings[:agent_id]
      described_class.setup
      previous = Legion::Logging.current_settings
      delivered = Queue.new
      Legion::Logging::Hooks.on_error { |_, fields| delivered << fields.slice(:exception_class, :operation) }
      Dir.mktmpdir('memory-exceptions') do |directory|
        Legion::Logging.setup(level: 'debug', format: :json, async: async, log_file: File.join(directory, 'errors.log'), log_stdout: false)
        inputs = [IOError, ArgumentError].product(%i[open_record save_record])
        inputs.each do |klass, operation|
          client.handle_exception(klass.new(marker), operation: operation)
        end
        labels = Array.new(4) { delivered.pop(timeout: 2) }
        expect(labels).to all(be_a(Hash))
        expect(Legion::Logging.stop_async_writer).to be(true) if async
        expect(described_class.flush!).to include(success: true)
        faults = described_class.recent.fetch(:faults)
        expect(faults.sum { |fault| fault[:count] }).to eq(4)
        expect(faults.inspect).not_to include(marker)
        if Gem::Version.new(Legion::Logging::VERSION) < Gem::Version.new('1.5.23') && labels.all?(&:empty?)
          expect(faults).to all(include(fault_class: 'unknown'))
        else
          expected = inputs.map { |klass, operation| [klass.name, operation.to_s] }
          expect(faults.map { |row| row.values_at(:fault_class, :operation) }).to match_array(expected)
        end
      ensure
        Legion::Logging.setup(async: false, **previous)
      end
    end
  end

  it 'prefers structured producer dimensions over caller and exception fallbacks' do
    report(payload: event.merge(exception_class: 'ArgumentError', operation: :read_record))
    report(payload: event.merge(exception_class: 'IOError', operation: :read_record))
    report(payload: event.merge(exception_class: 'IOError', operation: :write_record))
    described_class.flush!
    expect(described_class.recent[:faults]).to contain_exactly(
      include(fault_class: 'ArgumentError', operation: 'read_record', count: 1),
      include(fault_class: 'IOError', operation: 'read_record', count: 1),
      include(fault_class: 'IOError', operation: 'write_record', count: 1)
    )
  end

  it 'keeps status available while SQLite readiness and fault identifiers are computed' do
    described_class.shutdown
    tracer = described_class
    observed = []
    logger = Object.new
    logger.define_singleton_method(:info) do |sql|
      next unless sql.match?(/SELECT .*LIMIT 0/i)

      observed << tracer.status[:active]
      observed << tracer.shutdown[:reason]
    end
    db.loggers << logger
    tracer.setup
    db.loggers.delete(logger)
    expect(observed).to eq([false, :busy, false, :busy])
    expect(tracer.active?).to be(true)

    store = tracer.instance_variable_get(:@store)
    allow(store).to receive(:key).and_wrap_original do |method, **fields|
      expect(tracer.status).to include(active: true, pending: 0)
      method.call(**fields)
    end
    report
    expect(tracer.status).to include(active: true, pending: 1)
  ensure
    db.loggers.delete(logger)
  end

  it 'groups technical occurrences without retaining raw log data, starting a worker or replacing the logger' do
    original = Legion::Logging.method(:error)
    described_class.setup
    3.times { report }
    expect(described_class.status).to include(active: true, pending: 1, dropped: 0)
    expect(described_class.instance_variable_get(:@pending).inspect).not_to include(marker)
    expect(Thread.list.map(&:name)).not_to include('legion-error-tracer')
    expect(described_class.flush!).to include(success: true, durable: true, flushed: 1)
    expect(described_class.shutdown).to include(success: true)
    report
    described_class.setup
    expect(Legion::Logging.method(:error)).to eq(original)
    report
    described_class.flush!
    expect(described_class.recent[:faults]).to contain_exactly(
      include(level: 'error', count: 4, component: 'data', operation: 'save_record', fault_class: 'IOError', resolved: false)
    )
    expect(described_class.recent.inspect).not_to include(marker)
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).select_map(:content).join).not_to include(marker)
  end

  it 'rejects paths, identity text and unbounded data in the technical fields' do
    report(level: :fatal, payload: { operation: '/file/name', lex: 'operator@example.test', exception_class: 'x' * 1024 })
    described_class.flush!
    expect(described_class.recent[:faults]).to contain_exactly(
      include(level: 'fatal', count: 1, component: 'unknown', operation: 'unknown', fault_class: 'unknown')
    )
  end

  it 'uses the active maintenance pass and respects live debounce settings' do
    report
    client.decay_cycle(maintenance: false)
    expect(described_class.status[:pending]).to eq(1)
    client.decay_cycle
    expect(described_class.status[:pending]).to eq(0)
    report
    client.decay_cycle
    expect(described_class.status[:pending]).to eq(1)
    config[:error_tracer][:debounce_window] = 0
    client.decay_cycle
    expect(described_class.recent[:faults]).to contain_exactly(include(count: 2))
    expect(client.decay_cycle(maintenance: false)).to include(total: 0)
  end

  it 'bounds pending groups, scheduled writes and persisted count with visible overflow' do
    config[:error_tracer][:cleanup_threshold] = 2
    config[:trace][:local_batch_size] = 1
    config[:quota][:max_traces] = 1
    %w[first second third].each { |name| report(payload: event.merge(operation: name)) }
    expect(described_class.status).to include(pending: 2, dropped: 1)
    expect(described_class.flush!).to include(processed: 1, flushed: 1, dropped: 0)
    expect(described_class.status).to include(pending: 1)
    expect(described_class.shutdown).to include(success: true, flushed: 0, dropped: 2)
    described_class.setup
    expect(described_class.recent[:faults]).to contain_exactly(include(operation: 'first', count: 1))
  end

  it 'does not exceed the configured byte budget or silently lose its overflow count' do
    config[:quota][:max_bytes] = 1
    2.times { report }
    expect(described_class.flush!).to include(flushed: 0, dropped: 2)
    expect(described_class.status).to include(pending: 0, dropped: 2)
    expect(described_class.recent[:faults]).to be_empty
  end

  { recent: :memory_error_trace_read, recover: :memory_error_trace_recover }.each do |method, operation|
    it "reports the specific #{method} operation without publishing private data or recursively counting the error" do
      backend = described_class.instance_variable_get(:@store)
      allow(backend).to receive(method).and_raise(Sequel::DatabaseError, marker)
      expect(described_class).to receive(:handle_exception) do |error, **options|
        expect(options).to include(level: :warn, operation: operation, error_class: 'Sequel::DatabaseError')
        expect(error.backtrace).not_to be_empty
        expect(error.backtrace).to all(match(%r{\Alegion/.*\.rb:\d+\z}))
        expect(error.cause).to be_nil
        expect([error.message, error.backtrace, options].inspect).not_to include(marker)
        report(level: :fatal)
      end
      result = described_class.public_send(method, fault_id: 'a' * 64, count: 1)
      expect(result).to include(success: false, durable: false, reason: :persistence_failed)
      expect(described_class.status).to include(pending: 0)
    end
  end

  it 'requires an acknowledgment of the selected batch before discarding queued counts' do
    report
    backend = described_class.instance_variable_get(:@store)
    allow(backend).to receive(:persist).and_return(processed: 0, dropped: 0, rejected: 0)
    expect(described_class.shutdown).to include(success: false, durable: false, reason: :incomplete_drain, pending: 1)
    expect(backend).to have_received(:persist).once
    expect(described_class.status).to include(active: true, pending: 1)
    allow(backend).to receive(:persist).and_call_original
    expect(described_class.shutdown).to include(success: true, durable: true, flushed: 1)
  end

  it 'stops on a stalled batch and commits only the remaining groups on retry' do
    config[:trace][:local_batch_size] = 1
    %w[first second third].each { |name| report(payload: event.merge(operation: name)) }
    calls = 0
    allow(described_class).to receive(:flush_batch).and_wrap_original do |method, **options|
      calls += 1
      next method.call(**options) if calls == 1

      { success: true, processed: 0, flushed: 0 }
    end
    expect(described_class.shutdown).to include(success: false, reason: :incomplete_drain, flushed: 1, pending: 2)
    expect(calls).to eq(2)
    expect(described_class.status).to include(active: true, pending: 2)
    report(level: :fatal)
    allow(described_class).to receive(:flush_batch).and_call_original
    expect(described_class.shutdown).to include(success: true, flushed: 2)
    expect(described_class.status).to include(active: false, pending: 0)
    described_class.setup
    expect(described_class.recent[:faults].map { |row| row[:count] }).to eq([1, 1, 1])
  end

  it 'retains failed shutdown batches and suppresses recursive logging while retrying' do
    report
    backend = described_class.instance_variable_get(:@store)
    allow(backend).to receive(:persist).and_raise(Sequel::DatabaseError, marker)
    expect(described_class).to receive(:handle_exception) do |error, **options|
      expect(error.message).not_to include(marker)
      expect(options).to include(level: :warn, operation: :memory_error_trace_write, error_class: 'Sequel::DatabaseError')
      expect(error.backtrace).not_to be_empty
      report(level: :fatal)
    end
    expect(described_class.shutdown).to include(success: false, reason: :persistence_failed)
    expect(described_class.status).to include(active: true, pending: 1)
    allow(backend).to receive(:persist).and_call_original
    expect(described_class.shutdown).to include(success: true, flushed: 1)
    expect(described_class.status).to include(active: false, pending: 0)
    described_class.setup
    backend = described_class.instance_variable_get(:@store)
    allow(backend).to receive(:persist).and_wrap_original do |method, **args|
      report(level: :fatal)
      method.call(**args)
    end
    report
    expect(described_class.flush!).to include(success: true)
    expect(described_class.status).to include(pending: 0)
    expect(described_class.recent[:faults]).to contain_exactly(include(level: 'error', count: 2))
  end

  it 'keeps a concurrent occurrence for the next flush' do
    report
    backend = described_class.instance_variable_get(:@store)
    allow(backend).to receive(:persist).and_wrap_original do |method, **args|
      Fiber.new { Legion::Settings.with_overlay(extensions: { agentic: { memory: config } }) { report } }.resume
      method.call(**args)
    end
    described_class.flush!
    expect(described_class.status).to include(pending: 1)
    allow(backend).to receive(:persist).and_call_original
    described_class.flush!
    expect(described_class.recent[:faults]).to contain_exactly(include(count: 2))
  end

  it 'requires a current recovery acknowledgment and prevents a different agent from reading or resolving it' do
    report
    described_class.flush!
    fault = described_class.recent[:faults].first
    report
    expect(described_class.recover(fault_id: fault[:fault_id], count: 1)).to include(success: false, reason: :pending)
    described_class.flush!
    expect(described_class.recover(fault_id: fault[:fault_id], count: 1)).to include(success: false)
    expect(described_class.recover(fault_id: fault[:fault_id], count: 2)).to include(success: true)
    expect(described_class.recent[:faults]).to contain_exactly(include(resolved: true))
    report
    described_class.flush!
    expect(described_class.recent[:faults]).to contain_exactly(include(resolved: false, count: 3))
    described_class.shutdown
    config[:agent_id] = 'agent-two'
    described_class.setup
    expect(described_class.recent[:faults]).to be_empty
    expect(described_class.recover(fault_id: fault[:fault_id], count: 3)).to include(success: false)
    report
    described_class.flush!
    expect(described_class.recent[:faults]).to contain_exactly(include(count: 1))
  end

  it 'excludes technical counters from recall and reinforcement even with a known row ID or partition' do
    report
    described_class.flush!
    row = Legion::Data::Model::Local::Memory::Trace.on(database: db).first
    expect(row).to include(trace_type: 'operational_fault', origin: 'operational', reinforcement_count: 0)
    expect(client.retrieve_by_type(type: :episodic)).to include(count: 0)
    expect(client.retrieve_by_type(type: :operational_fault, agent_id: row[:partition_id])).to include(count: 0)
    expect(client.trace(trace_id: row[:trace_id], agent_id: row[:partition_id])).to include(found: false)
    expect(client.reinforce(trace_id: row[:trace_id], agent_id: row[:partition_id])).to include(found: false)
    expect(client.retrieve_and_reinforce(agent_id: row[:partition_id])).to include(count: 0)
    expect(client.store.all_traces).to be_empty
    expect(client.decay_cycle).to include(decayed: 0, pruned: 0, total: 0)
    expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).first).to eq(row)
  end

  it 'leaves memory-only operation bounded and never falls back to a shared trace backend' do
    described_class.shutdown
    allow(Legion::Data::Local).to receive(:connected?).and_return(false)
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:shared_store)
    described_class.setup
    report
    expect(described_class.flush!).to include(success: true, durable: false, flushed: 0)
    expect(described_class.shutdown).to include(success: true, durable: false, dropped: 1)
    expect(described_class.status).to include(active: false, pending: 0)
  end

  it 'excludes the precise legacy log envelope before the limit while preserving the row and ordinary error tags' do
    rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
    raw = "[Worker] #{marker}"
    rows.insert(trace_id: 'legacy', partition_id: 'agent-one', trace_type: 'episodic', origin: 'direct_experience',
                domain_tags: Legion::JSON.dump(%w[error worker]), content: raw, unresolved: true, created_at: Time.now.utc)
    inserted = client.store_trace(type: :episodic, content_payload: 'a manually reported defect',
                                  domain_tags: %w[error worker], unresolved: true)
    scoped = client.store_trace(agent_id: 'agent-one', identity: 'person', type: :episodic, content_payload: raw,
                                domain_tags: %w[error partner:person], unresolved: true)
    expect(scoped).to include(stored: true)
    expect(client.trace(trace_id: 'legacy')).to include(found: false)
    expect(client.reinforce(trace_id: 'legacy')).to include(found: false)
    expect(client.retrieve_ranked(trace_ids: ['legacy'])).to include(traces: [])
    expect(client.retrieve_by_domain(agent_id: 'agent-one', domain_tag: 'error', limit: 1)[:traces])
      .to contain_exactly(include(trace_id: inserted[:trace_id]))
    config[:quota][:max_traces] = 1
    expect(client.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked)
    Dir.mktmpdir('technical-snapshot') do |directory|
      config[:snapshot][:directory] = directory
      saved = Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot.save_snapshot(agent_id: 'agent-one', runtime: true)
      expect(File.binread(saved.fetch(:path))).not_to include(marker)
    end
    expect(rows.where(trace_id: 'legacy').first).to include(content: raw, unresolved: true, reinforcement_count: 0)
  end
end
