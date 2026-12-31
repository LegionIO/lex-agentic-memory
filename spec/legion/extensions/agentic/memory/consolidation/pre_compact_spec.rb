# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Consolidation::PreCompact do
  let(:store) do
    Class.new do
      attr_reader :traces, :flushed

      def initialize
        @traces = []
        @flushed = false
      end

      def write_trace(trace:, **)
        @traces << trace
        trace[:trace_id]
      end

      def flush
        @flushed = true
      end
    end.new
  end

  let(:session) do
    [
      { role: :user, content: 'We decided to use local memory because vLLM was failing.' },
      { role: :assistant, content: 'I found the root cause and fixed the startup crash.' },
      { role: :user, content: 'Always keep embeddings local.' }
    ]
  end

  it 'extracts high-signal compaction details and stores them as traces' do
    result = described_class.before_compact(session: session, agent_id: 'agent-1', store: store)

    expect(result[:success]).to be true
    expect(result[:saved]).to be >= 3
    expect(store.flushed).to be true
    expect(store.traces.map { |trace| trace[:partition_id] }.uniq).to eq(['agent-1'])
    expect(store.traces.flat_map { |trace| trace[:domain_tags] }).to include('pre_compact', 'decisions', 'preferences', 'problems')
  end

  it 'promotes extracted entries to Apollo when an ingest writer is provided' do
    apollo = class_double('Apollo', ingest: true)

    described_class.before_compact(session: session, agent_id: 'agent-1', store: store, apollo: apollo)

    expect(apollo).to have_received(:ingest).at_least(:once)
  end

  context 'with committed source-bearing summaries' do
    include_context 'with local memory SQLite'

    let(:store) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'agent-1') }
    let(:session) do
      { id: 'session-1', messages: [1, 2].map do |event|
        { content: 'Always retain the source.', role: :user, speaker: "speaker-#{event}",
          occurred_at: '2026-12-01T10:00:00Z', basis: [['chat', "event-#{event}", 'revision-1']] }
      end }
    end

    it 'reconciles the lifecycle aliases across a cold read without another row or reinforcement' do
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:shared_store).and_return(store)
      %i[session transcript messages].each do |key|
        result = Legion::Extensions::Agentic::Memory.handle_pre_compact_event(event: { agent: 'agent-1', key => session })
        expect(result[:success]).to be true
      end
      rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
      expect(rows.count).to eq(2)
      cold = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'agent-1')
      expect(described_class.before_compact(session: session, agent_id: 'agent-1', store: cold)).to include(success: true, saved: 0)
      expect(cold.all_traces.map { |trace| trace[:source_agent_id] }.uniq).to eq(['agent-1'])
      expect(cold.all_traces.map { |trace| trace[:origin] }.uniq).to eq([:derived_summary])
      expect(cold.all_traces.map { |trace| trace[:reinforcement_count] }.uniq).to eq([0])
      expect(cold.all_traces.map { |trace| trace[:content_payload][:basis] }).to match_array(session[:messages].map { |message| message[:basis] })
      expect(cold.all_traces.map { |trace| trace[:content_payload][:speaker] }).to match_array(%w[speaker-1 speaker-2])
      expect(rows.count).to eq(2)
    end

    it 'reports a false flush or conflicting summary without claiming durability or promotion' do
      apollo = class_double('Apollo', ingest: true)
      allow(store).to receive(:flush).and_return(false)
      expect(described_class.before_compact(session: session, agent_id: 'agent-1', store: store, apollo: apollo))
        .to include(success: false, reason: :persistence_failed, saved: 0)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(0)
      expect(apollo).not_to have_received(:ingest)
      allow(store).to receive(:flush).and_call_original
      expect(described_class.before_compact(session: session, agent_id: 'agent-1', store: store)[:success]).to be true
      trace = store.all_traces.first
      store.write_trace(trace: trace.merge(content_payload: trace[:content_payload].merge(text: 'Different saved claim')))
      store.flush
      expect(described_class.before_compact(session: session, agent_id: 'agent-1', store: store))
        .to include(success: false, reason: :persistence_failed, saved: 0)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(2)
    end

    it 'refuses persistence through the native failure path when the additive migration is absent' do
      db.alter_table(:memory_traces) { drop_column :source_agent_id }
      expect(described_class.before_compact(session: session, agent_id: 'agent-1', store: store))
        .to include(success: false, reason: :persistence_failed, saved: 0)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(0)
    end

    it 'uses the native global context contract without transmitting personal attribution' do
      apollo = class_double('Apollo', ingest: true)
      materials = []
      allow(apollo).to receive(:ingest) { |**payload|
        materials << payload
        true
      }
      described_class.before_compact(session: session, agent_id: 'agent-1', store: store, apollo: apollo)
      expect(materials).to all(include(content: 'Always retain the source.', is_inference: true,
                                       context: { origin: 'derived_summary', is_inference: true }))
      expect(materials.flat_map(&:keys)).not_to include(:raw_content, :source_agent, :speaker, :occurred_at, :basis)
      expect(materials.map { |payload| payload[:tags] }).to all(eq(%w[pre_compact preferences]))
      expect(materials.map { |payload| Legion::JSON.load(Legion::JSON.dump(payload[:context])) })
        .to all(eq(origin: 'derived_summary', is_inference: true))
    end

    it 'keeps lifecycle compaction local and logs the absent publication writer even when Apollo is available' do
      global = Module.new
      local = Module.new
      stub_const('Legion::Apollo', global)
      stub_const('Legion::Apollo::Local', local)
      allow(global).to receive(:ingest)
      allow(local).to receive(:ingest)
      logger = double('compaction logger', info: nil)
      allow(described_class).to receive(:log).and_return(logger)
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:shared_store).and_return(store)
      result = Legion::Extensions::Agentic::Memory.handle_pre_compact_event(event: { agent: 'agent-1', session: session })
      expect(result).to include(success: true, saved: 2, summary: include(preferences: ['Always retain the source.']))
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(2)
      expect(global).not_to have_received(:ingest)
      expect(local).not_to have_received(:ingest)
      expect(logger).to have_received(:info).with('[memory] operation=memory_pre_compact_apollo status=not_requested reason=no_writer')
    end

    it 'publishes only committed summary IDs to the same warm client without flushing pending edits or restoring deleted rows' do
      helper = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new
      cached = client.store
      first = helper.new_trace(type: :semantic, content_payload: 'earlier record', partition_id: 'default')
      deleted = helper.new_trace(type: :semantic, content_payload: 'deleted record', partition_id: 'default')
      pending = helper.new_trace(type: :semantic, content_payload: 'pending record', partition_id: 'default')
      cached.write_trace(trace: first)
      cached.write_trace(trace: deleted)
      cached.flush
      Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: deleted[:trace_id]).delete
      cached.write_trace(trace: pending)
      cached.delete_trace(trace_id: first[:trace_id])
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:shared_store).and_raise('compaction must not select a shared backend')
      views = []
      allow(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store).to receive(:new).and_wrap_original do |constructor, **arguments|
        views << constructor.call(**arguments)
        views.last
      end
      expect(described_class.before_compact(session: session, agent_id: 'default')).to include(success: true, saved: 2)
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:shared_store).and_call_original
      recalled = client.retrieve_by_domain(domain_tag: 'pre_compact')
      expect(recalled[:traces].map { |trace| trace[:content_payload][:basis] }).to match_array(session[:messages].map { |message| message[:basis] })
      expect(client.trace(trace_id: recalled[:traces].first[:trace_id])[:found]).to be true
      expect(client.store).to equal(cached)
      rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
      expect(rows.count).to eq(3)
      expect(rows.where(trace_id: pending[:trace_id]).count).to eq(0)
      expect(rows.where(trace_id: deleted[:trace_id]).count).to eq(0)
      expect(views.last.count).to eq(2)
      expect(cached.pending_changes?).to be true
      expect(rows.where(trace_id: first[:trace_id]).count).to eq(1)
    end

    it 'does not publish another agent partition into the warm client' do
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new
      cached = client.store
      expect(described_class.before_compact(session: session, agent_id: 'agent-1')).to include(success: true, saved: 2)
      expect(cached.count).to eq(0)
      expect(client.retrieve_by_domain(domain_tag: 'pre_compact')[:traces]).to eq([])
      expect(client.retrieve_by_domain(domain_tag: 'pre_compact', agent_id: 'agent-1')[:traces].size).to eq(2)
    end

    it 'does not claim saves or publish while the owning outer transaction is still pending' do
      apollo = class_double('Apollo', ingest: true)
      db.transaction do
        expect(described_class.before_compact(session: session, agent_id: 'agent-1', apollo: apollo))
          .to include(success: false, reason: :persistence_failed, saved: 0)
        expect(apollo).not_to have_received(:ingest)
      end
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(2)
      expect(described_class.before_compact(session: session, agent_id: 'agent-1')).to include(success: true, saved: 0)
    end

    it 'reports unavailable local storage without falling back to the shared store' do
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_return(nil)
      allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:shared_store)
      expect(described_class.before_compact(session: session, agent_id: 'agent-1'))
        .to include(success: false, reason: :persistence_failed, saved: 0)
      expect(Legion::Extensions::Agentic::Memory::Trace).not_to have_received(:shared_store)
    end
  end
end
