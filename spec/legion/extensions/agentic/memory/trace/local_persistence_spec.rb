# frozen_string_literal: true

require 'sequel'
require 'sequel/extensions/migration'
require 'logger'
require 'stringio'

require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe 'lex-memory local SQLite persistence' do
  let(:store) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new }
  let(:trace_helper) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace }

  let(:semantic_trace) do
    trace_helper.new_trace(
      type:            :semantic,
      content_payload: { fact: 'SQLite is persistent' },
      domain_tags:     ['storage']
    )
  end

  let(:episodic_trace) do
    trace_helper.new_trace(
      type:            :episodic,
      content_payload: { event: 'first boot' },
      domain_tags:     ['boot']
    )
  end

  include_context 'with local memory SQLite'

  describe '#save_to_local' do
    it 'round-trips source-agent identity while a legacy narrow update preserves the added column' do
      original = semantic_trace.merge(source_agent_id: 'source-agent', origin: :derived_summary,
                                      content_payload: { basis: [%w[chat event-1 revision-1]], speaker: 'speaker-1',
                                                         occurred_at: '2026-12-01T10:00:00Z' })
      id = store.write_trace(trace: original)
      expect(store.flush).to be true
      rows = Legion::Data::Model::Local::Memory::Trace.on(database: db)
      rows.where(trace_id: id).update(strength: 0.7)
      cold = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      expect(cold.trace(trace_id: id)).to include(source_agent_id: 'source-agent', origin: :derived_summary,
                                                  content_payload: original[:content_payload], strength: 0.7)
      legacy = semantic_trace.merge(trace_id: 'legacy-row')
      store.write_trace(trace: legacy)
      expect(store.flush).to be true
      expect(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new.trace(trace_id: 'legacy-row')[:source_agent_id]).to be_nil
    end

    it 'round-trips scalar array content through a cold local reader' do
      payload = [1, true, nil, false, -2.5]
      trace = semantic_trace.merge(content_payload: payload)

      store.write_trace(trace: trace)
      expect(store.flush).to be(true)

      cold = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      expect(cold.trace(trace_id: trace[:trace_id])).to include(content_payload: payload, content: payload)
    end

    it 'honors small persistence batches and link budgets without truncating existing associations' do
      policy = Legion::Extensions::Agentic::Memory.default_settings[:trace].merge(local_batch_size: 1, coactivation_threshold: 1, max_associations: 2)
      allow(Legion::Settings).to receive(:[]).and_call_original
      config = Legion::Extensions::Agentic::Memory.default_settings
      config[:trace] = policy
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: config })
      ids = Array.new(4) { store.write_trace(trace: trace_helper.new_trace(type: :semantic, content_payload: {})) }
      ids.drop(1).each { |id| store.record_coactivation!(trace_id_a: ids.first, trace_id_b: id) }
      expect(store.save_to_local).to be(true)
      policy[:max_associations] = 1
      restored = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      expect(restored.trace(trace_id: ids.first)[:associated_traces]).to eq(ids[1, 2])
      restored.delete_many(trace_ids: ids.drop(1))
      expect(restored.save_to_local).to be(true)
      expect(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new.all_traces).to contain_exactly(include(trace_id: ids.first, associated_traces: []))
    end

    it 'persists traces to the SQLite database' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)
      store.save_to_local

      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(2)
    end

    it 'persists trace fields accurately' do
      store.write_trace(trace: semantic_trace)
      store.save_to_local

      row = Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: semantic_trace[:trace_id]).first
      expect(row).not_to be_nil
      expect(row[:trace_type]).to eq('semantic')
      expect(row[:strength]).to eq(semantic_trace[:strength])
    end

    it 'persists associations to the SQLite database' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation!(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id]) }
      store.save_to_local

      expect(Legion::Data::Model::Local::Memory::Association.on(database: db).count).to be > 0
    end

    it 'updates an existing trace row on subsequent saves' do
      store.write_trace(trace: semantic_trace)
      store.save_to_local

      store.write_trace(trace: semantic_trace.merge(strength: 0.99))
      store.save_to_local

      row = Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: semantic_trace[:trace_id]).first
      expect(row[:strength]).to eq(0.99)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(1)
    end

    it 'persists only the changed trace row on subsequent saves' do
      traces = Array.new(3) do |index|
        trace_helper.new_trace(
          type:            :semantic,
          content_payload: { fact: "trace #{index}" },
          domain_tags:     ['storage']
        )
      end
      traces.each { |trace| store.write_trace(trace: trace) }
      store.save_to_local

      io = StringIO.new
      logger = Logger.new(io)
      logger.level = Logger::DEBUG
      Legion::Data::Local.connection.loggers << logger

      store.write_trace(trace: traces.first.merge(strength: 0.42))
      store.save_to_local

      trace_writes = io.string.scan(/(?:INSERT(?: OR REPLACE)? INTO|UPDATE) [`"]memory_traces[`"]/)
      expect(trace_writes.size).to eq(1)
    ensure
      Legion::Data::Local.connection.loggers.delete(logger) if logger
    end

    it 'removes pruned traces from the database' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)
      store.save_to_local

      # Prune semantic_trace from memory (simulate decay below threshold)
      store.delete_trace(trace_id: semantic_trace[:trace_id])
      store.save_to_local

      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(1)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).first[:trace_id]).to eq(episodic_trace[:trace_id])
    end

    it 'keeps association rows stable on a clean save' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation!(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id]) }
      store.save_to_local

      first_count = Legion::Data::Model::Local::Memory::Association.on(database: db).count

      store.save_to_local

      second_count = Legion::Data::Model::Local::Memory::Association.on(database: db).count
      expect(second_count).to eq(first_count)
    end

    it 'does not rewrite association rows when only trace fields change' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation!(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id]) }
      store.save_to_local

      io = StringIO.new
      logger = Logger.new(io)
      logger.level = Logger::DEBUG
      Legion::Data::Local.connection.loggers << logger

      store.write_trace(trace: semantic_trace.merge(strength: 0.77))
      store.save_to_local

      sql = io.string
      expect(sql).not_to match(/DELETE FROM [`"]memory_associations[`"]/)
      expect(sql).not_to match(/INSERT INTO [`"]memory_associations[`"]/)
    ensure
      Legion::Data::Local.connection.loggers.delete(logger) if logger
    end

    it 'only deletes explicitly removed rows in the current partition' do
      other_partition = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'agent-2')
      agent_two_trace = trace_helper.new_trace(
        type:            :episodic,
        content_payload: { event: 'agent 2 boot' },
        domain_tags:     ['boot'],
        partition_id:    'agent-2'
      )

      store.write_trace(trace: semantic_trace)
      other_partition.write_trace(trace: agent_two_trace)
      other_partition.save_to_local
      store.save_to_local

      store.delete_trace(trace_id: semantic_trace[:trace_id])
      store.save_to_local

      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).where(partition_id: 'agent-2').count).to eq(1)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: agent_two_trace[:trace_id]).count).to eq(1)
    end

    it 'keeps memory-only writes usable without acknowledging local persistence' do
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
      id = store.write_trace(trace: semantic_trace)
      expect(store.flush).to be(false)
      expect(store.trace(trace_id: id)).to include(content_payload: semantic_trace[:content_payload])
    end

    it 'raises on a lost SQLite connection and retains staged writes and links for one retry' do
      first = store.write_trace(trace: semantic_trace)
      second = store.write_trace(trace: episodic_trace)
      store.record_coactivation!(trace_id_a: first, trace_id_b: second)
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
      expect { store.flush }.to raise_error(Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict)

      allow(Legion::Data::Local).to receive(:connected?).and_return(true)
      expect(store.class.new.count).to eq(0)
      expect(store.flush).to be(true)
      expect(store.flush).to be(true)
      reader = store.class.new
      expect(reader.count).to eq(2)
      expect(reader.associations[first][second]).to eq(1)
    end

    it 'reports a failed public write when a previously available store loses its handle' do
      client = Legion::Extensions::Agentic::Memory::Trace::Client.new(store: store)
      allow(Legion::Data::Local).to receive(:connection).and_return(nil)
      expect(client.store_trace(type: :semantic, content_payload: {})).to include(success: false, stored: false, reason: :persistence_failed)
    end
  end

  describe Legion::Extensions::Agentic::Memory::Trace::Helpers::Store, 'with independent writers in one partition' do
    it 'does not interpret an older snapshot as an instruction to delete new rows or links' do
      lagging = described_class.new
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)
      3.times { store.record_coactivation!(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id]) }
      store.flush
      extra = trace_helper.new_trace(type: :semantic, content_payload: 'independent')
      lagging.write_trace(trace: extra)
      lagging.flush

      fresh = described_class.new
      expect(fresh.count).to eq(3)
      expect(fresh.trace(trace_id: semantic_trace[:trace_id])[:associated_traces]).to eq([episodic_trace[:trace_id]])
      expect(Legion::Data::Model::Local::Memory::Association.on(database: db).count).to eq(2)
    end

    it 'adds concurrent coactivations and preserves independent links at a shared endpoint' do
      third = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(type: :semantic, content_payload: 'third')
      a, b, c = [semantic_trace, episodic_trace, third].map { |trace| store.write_trace(trace: trace) }
      store.flush
      lagging = described_class.new
      2.times { store.record_coactivation!(trace_id_a: a, trace_id_b: b) }
      3.times { store.record_coactivation!(trace_id_a: a, trace_id_b: c) }
      store.flush
      lagging.record_coactivation!(trace_id_a: a, trace_id_b: b)
      lagging.flush

      fresh = described_class.new
      expect(fresh.associations[a][b]).to eq(3)
      expect(fresh.associations[b][a]).to eq(3)
      expect(fresh.trace(trace_id: a)[:associated_traces]).to contain_exactly(b, c)
      expect(fresh.trace(trace_id: b)[:associated_traces]).to eq([a])
      expect(Legion::Data::Model::Local::Memory::Association.on(database: db).count).to eq(4)
    end

    it 'merges disjoint fields and refuses a stale update to an already changed field' do
      id = store.write_trace(trace: semantic_trace)
      store.flush
      lagging = described_class.new
      conflict_writer = described_class.new
      store.write_trace(trace: semantic_trace.merge(strength: 0.35))
      store.flush
      lagging.write_trace(trace: lagging.trace(trace_id: id).merge(confidence: 0.9))
      lagging.flush
      conflict_writer.write_trace(trace: conflict_writer.trace(trace_id: id).merge(strength: 0.85))

      expect { conflict_writer.flush }.to raise_error(Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict)
      expect(described_class.new.trace(trace_id: id)).to include(strength: 0.35, confidence: 0.9)
    end

    it 'cannot recreate an erased row or link through a late update' do
      id = store.write_trace(trace: semantic_trace)
      peer = store.write_trace(trace: episodic_trace)
      store.flush
      lagging = described_class.new
      linker = described_class.new
      store.delete_trace(trace_id: id)
      store.flush
      lagging.write_trace(trace: lagging.trace(trace_id: id).merge(strength: 0.7))
      linker.record_coactivation!(trace_id_a: id, trace_id_b: peer)

      expect { lagging.flush }.to raise_error(Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict)
      expect { linker.flush }.to raise_error(Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict)
      expect(described_class.new.trace(trace_id: id)).to be_nil
      expect(Legion::Data::Model::Local::Memory::Association.on(database: db).count).to eq(0)
    end

    it 'rejects a conflicting ID without replacing the row in another partition' do
      store.write_trace(trace: semantic_trace)
      store.flush
      foreign = described_class.new(partition_id: 'other')
      foreign.write_trace(trace: semantic_trace.merge(partition_id: 'other', content_payload: 'foreign'))

      expect { foreign.flush }.to raise_error(Sequel::UniqueConstraintViolation)
      expect(described_class.new.trace(trace_id: semantic_trace[:trace_id])[:content_payload]).to eq(semantic_trace[:content_payload])
    end

    it 'retains dirty rows and link increments until the transaction commits' do
      a = store.write_trace(trace: semantic_trace)
      b = store.write_trace(trace: episodic_trace)
      store.record_coactivation!(trace_id_a: a, trace_id_b: b)
      db.run("CREATE TRIGGER block_link BEFORE INSERT ON memory_associations BEGIN SELECT RAISE(ABORT, 'blocked'); END")
      expect { store.flush }.to raise_error(Sequel::DatabaseError)
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(0)

      db.run('DROP TRIGGER block_link')
      store.flush
      expect(Legion::Data::Model::Local::Memory::Trace.on(database: db).count).to eq(2)
      expect(described_class.new.associations[a][b]).to eq(1)
    end
  end

  describe '#load_from_local' do
    it 'restores traces from the database into a fresh store' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      expect(fresh.count).to eq(2)
      expect(fresh.trace(trace_id: semantic_trace[:trace_id])).not_to be_nil
      expect(fresh.trace(trace_id: episodic_trace[:trace_id])).not_to be_nil
    end

    it 'restores numeric emotional_valence values from local persistence' do
      trace = trace_helper.new_trace(
        type:              :semantic,
        content_payload:   { fact: 'symbolized' },
        domain_tags:       ['json'],
        emotional_valence: 0.8
      )
      store.write_trace(trace: trace)
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      restored = fresh.trace(trace_id: trace[:trace_id])

      expect(restored[:emotional_valence]).to be_within(0.001).of(0.8)
    end

    it 'normalizes legacy JSON emotional_valence payloads on load' do
      trace = trace_helper.new_trace(
        type:            :semantic,
        content_payload: { fact: 'legacy' },
        domain_tags:     ['json']
      )
      store.write_trace(trace: trace)
      store.save_to_local

      Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: trace[:trace_id]).update(emotional_valence: '{"valence":0.8}')

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      restored = fresh.trace(trace_id: trace[:trace_id])

      expect(restored[:emotional_valence]).to be_within(0.001).of(0.8)
    end

    it 'restores associations from the database into a fresh store' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation!(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id]) }
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      expect(fresh.associations[semantic_trace[:trace_id]]).not_to be_empty
    end

    it 'loads only traces for the requested partition' do
      other_partition = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'agent-2')
      agent_two_trace = trace_helper.new_trace(
        type:            :episodic,
        content_payload: { event: 'agent 2 boot' },
        domain_tags:     ['boot'],
        partition_id:    'agent-2'
      )

      store.write_trace(trace: semantic_trace)
      other_partition.write_trace(trace: agent_two_trace)
      store.save_to_local
      other_partition.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'default')
      other = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'agent-2')

      expect(fresh.trace(trace_id: semantic_trace[:trace_id])).not_to be_nil
      expect(fresh.trace(trace_id: agent_two_trace[:trace_id])).to be_nil
      expect(other.trace(trace_id: agent_two_trace[:trace_id])).not_to be_nil
      expect(other.trace(trace_id: semantic_trace[:trace_id])).to be_nil
    end

    it 'is a no-op when Local is not connected' do
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
      expect { store.load_from_local }.not_to raise_error
    end
  end

  describe 'round-trip: save then load' do
    it 'produces identical trace data in a fresh store' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      restored = fresh.trace(trace_id: semantic_trace[:trace_id])

      expect(restored[:trace_id]).to eq(semantic_trace[:trace_id])
      expect(restored[:trace_type]).to eq(:semantic)
      expect(restored[:strength]).to eq(semantic_trace[:strength])
      expect(restored[:domain_tags]).to eq(semantic_trace[:domain_tags])
      expect(restored[:origin]).to eq(semantic_trace[:origin])
    end

    it 'restores content hash with symbol keys' do
      store.write_trace(trace: semantic_trace)
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      restored = fresh.trace(trace_id: semantic_trace[:trace_id])
      expect(restored[:content]).to be_a(Hash)
      expect(restored[:content][:fact]).to eq('SQLite is persistent')
    end

    it 'restores domain_tags as an array' do
      store.write_trace(trace: semantic_trace)
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      restored = fresh.trace(trace_id: semantic_trace[:trace_id])
      expect(restored[:domain_tags]).to eq(['storage'])
    end

    it 'preserves storage_tier as a symbol' do
      store.write_trace(trace: semantic_trace)
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      restored = fresh.trace(trace_id: semantic_trace[:trace_id])
      expect(restored[:storage_tier]).to eq(:hot)
    end

    it 'preserves association coactivation counts' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation!(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id]) }
      store.save_to_local

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new
      count = fresh.associations[semantic_trace[:trace_id]][episodic_trace[:trace_id]]
      expect(count).to eq(threshold)
    end

    it 'loads associations by partition instead of one trace-id IN list' do
      store.write_trace(trace: semantic_trace)
      store.write_trace(trace: episodic_trace)

      threshold = Legion::Extensions::Agentic::Memory.settings[:trace][:coactivation_threshold]
      threshold.times { store.record_coactivation!(trace_id_a: semantic_trace[:trace_id], trace_id_b: episodic_trace[:trace_id]) }
      store.save_to_local

      io = StringIO.new
      logger = Logger.new(io)
      logger.level = Logger::DEBUG
      Legion::Data::Local.connection.loggers << logger

      fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new

      expect(fresh.associations[semantic_trace[:trace_id]][episodic_trace[:trace_id]]).to eq(threshold)
      expect(io.string).to include('memory_associations')
      expect(io.string).to include('partition_id')
      expect(io.string).not_to match(/trace_id_a[`"]? IN/i)
    ensure
      Legion::Data::Local.connection.loggers.delete(logger) if logger
    end
  end
end
