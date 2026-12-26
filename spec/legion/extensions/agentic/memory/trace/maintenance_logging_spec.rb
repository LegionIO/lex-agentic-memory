# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'
require 'tmpdir'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Client, 'memory workflow logging' do
  include_context 'with local memory SQLite'

  let(:memory) { Legion::Extensions::Agentic::Memory::Trace }
  let(:client) { described_class.new }
  let(:log_path) { File.join(@directory, 'maintenance.log') }
  let(:settings) { Legion::Extensions::Agentic::Memory.default_settings }
  let(:rows) { Legion::Data::Model::Local::Memory::Trace.on(database: db) }

  around do |example|
    previous = Legion::Logging.current_settings
    settings[:trace][:local_batch_size] = 2
    Dir.mktmpdir('memory-logging') do |directory|
      @directory = directory
      Legion::Logging.setup(level: 'debug', format: :json, async: false, log_file: log_path, log_stdout: false)
      Legion::Settings.with_overlay(extensions: { agentic: { memory: settings } }, logging: { level: :debug }) { example.run }
    ensure
      Legion::Logging.setup(async: false, **previous)
    end
  end

  def events
    File.foreach(log_path).filter_map do |line|
      next unless line.start_with?('{')

      event = Legion::JSON.load(line)
      [event.fetch(:level).to_sym, event.fetch(:message), event[:method]]
    end
  end

  def seed(id, partition: 'default', **fields)
    old = Time.now.utc - 604_800
    rows.insert({ trace_id: id, partition_id: partition, trace_type: 'semantic', content: 'private fixture',
                  domain_tags: '[]', strength: 0.7, peak_strength: 0.7, created_at: old, last_reinforced: old,
                  last_decayed: old, storage_tier: 'hot' }.merge(fields))
  end

  def scheduled
    events.select { |_, message, _| message.include?('scheduled=true') }
  end

  it 'emits one start and finish under the original workflow context for a bounded cold page' do
    3.times { |i| seed("sensitive-#{i}") }
    result = client.with_log_context(:heartbeat) { client.decay_cycle(scheduled: true) }
    expect(result).to include(examined: 2, decayed: 2, more: true)
    expect(scheduled.size).to eq(2)
    expect(scheduled.map(&:first)).to eq(%i[debug info])
    expect(scheduled.map(&:last)).to eq(%w[heartbeat heartbeat])
    expect(scheduled.first[1]).to include('event=start', 'operation=decay')
    expect(scheduled.last[1]).to include('event=finish', 'status=pending', 'warm=false', 'examined=2',
                                         'updated=2', 'retained=2', 'page_slots_left=0', 'more=true', 'elapsed_ms=')
    expect(memory.cached_store).to be_nil
    expect(events.to_s).not_to match(/private fixture|sensitive-/)
  end

  it 'reports moves and protected slots on the warm path without logging a payload or owner tag' do
    seed('private', domain_tags: '["owner:private-name"]')
    seed('other')
    client.store
    expect(client.migrate_tier(scheduled: true)).to include(migrated: 1, examined: 2, more: false)
    expect(scheduled.size).to eq(2)
    expect(scheduled.last[1]).to include('operation=tier', 'warm=true', 'examined=2', 'selected=1',
                                         'migrated=1', 'more=false', 'status=complete')
    expect(events.to_s).not_to match(/private-name|private fixture/)
  end

  it 'counts both partitions once without exposing the active agent' do
    seed('configured')
    seed('secondary', partition: 'private-agent')
    memory.bind_maintenance!(boot: { agent_id: 'private-agent', generation: Object.new.freeze })
    expect(client.decay_cycle(scheduled: true)).to include(decayed: 1)
    expect(scheduled.size).to eq(2)
    expect(scheduled.last[1]).to include('primary=true', 'host=true', 'examined=2', 'decayed=2', 'retained=2')
    expect(events.to_s).not_to include('private-agent')
  end

  it 'distinguishes quota progress from a blocked quota' do
    settings[:quota][:max_traces] = 1
    seed('protected', unresolved: true)
    seed('firmware', trace_type: 'firmware')
    2.times { |i| seed("ordinary-#{i}") }
    expect(client.enforce_quota(scheduled: true)).to include(success: true, evicted: 2, within_limits: false)
    expect(scheduled.last[1]).to include('operation=quota', 'status=pending', 'reason=batch_limit', 'evicted=2')
    expect(client.enforce_quota(scheduled: true)).to include(success: false, reason: :quota_blocked)
    expect(scheduled.map(&:first)).to eq(%i[debug info debug warn])
    expect(scheduled.last[1]).to include('status=blocked', 'reason=quota_blocked', 'within_limits=false')
  end

  it 'reports a shutdown without opening storage or claiming a completed pass' do
    expect(memory).not_to receive(:scheduled_maintenance)
    Legion::Settings.with_overlay(client: { shutting_down: true }) do
      expect(client.migrate_tier(scheduled: true)).to include(deferred: true, reason: :shutting_down)
    end
    expect(scheduled.size).to eq(2)
    expect(scheduled.last[1]).to include('status=deferred', 'reason=shutting_down', 'examined=0')
  end

  it 'reports a failed scheduled write with its original exception and propagates it' do
    error = IOError.new('scheduled write failed')
    allow(memory).to receive(:scheduled_maintenance).and_raise(error)
    expect(client).to receive(:handle_exception).with(error, level: :error, handled: false, operation: :memory_scheduled_maintenance,
                                                            kind: :tier, elapsed_ms: a_kind_of(Numeric))
    expect { client.migrate_tier(scheduled: true) }.to(raise_error { |raised| expect(raised).to equal(error) })
    expect(scheduled.size).to eq(1)
    expect(scheduled.first[1]).to include('event=start')
  end

  it 'keeps the retrieval and storage decisions visible without emitting the request body' do
    result = client.store_trace(type: :semantic, content_payload: 'private fixture', domain_tags: ['private-label'])
    expect(client.retrieve_ranked(trace_ids: [result.fetch(:trace_id)])[:traces].size).to eq(1)
    expect(client.retrieve_by_domain(domain_tag: 'owner:private-name')).to include(reason: :identity_required)
    messages = events.map { |_, text, _| text }.join(' ')
    expect(messages).to include('operation=store_trace', 'stored=true', 'operation=retrieve_ranked', 'ranked=1',
                                'operation=retrieve_by_domain', 'reason=identity_required')
    expect(messages).not_to include('private fixture')
    expect(messages).not_to match(/private-label|private-name/)
  end
end
