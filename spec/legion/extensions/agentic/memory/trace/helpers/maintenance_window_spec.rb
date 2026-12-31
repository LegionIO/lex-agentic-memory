# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/memory/trace/sqlite_context'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenanceWindow do
  let(:store_class) { Legion::Extensions::Agentic::Memory::Trace::Helpers::Store }
  let(:store) { store_class.new(partition_id: 'sample') }

  def add_trace(target: store, **)
    trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
      type: :semantic, content_payload: 'fixture', partition_id: 'sample'
    )
    target.write_trace(trace: trace)
  end

  def page(kind: :decay, limit: 2, target: store, **)
    target.maintenance_slice(kind: kind, limit: limit) do |traces, more:, examined:|
      [traces.map { |row| row.fetch(:trace_id) }, more, examined]
    end
  end

  context 'with an in-memory store' do
    before { allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_return(nil) }

    it 'separates stores and timers and defers appends to the next cycle' do
      ids = Array.new(3) { add_trace }
      other = store_class.new(partition_id: 'sample')
      extra = add_trace(target: other)
      expect(store).not_to receive(:all_traces)
      expect(page).to eq([ids.first(2), true, 2])
      appended = add_trace
      expect(page(kind: :tier)).to eq([ids.first(2), true, 2])
      expect(page(target: other)).to eq([[extra], false, 1])
      expect(page).to eq([[ids.last], false, 1])
      expect(page(kind: :tier)).to eq([[ids.last, appended], false, 2])
      expect(page).to eq([ids.first(2), true, 2])
    end

    it 'charges deleted positions to the current page without scanning ahead' do
      ids = Array.new(5) { add_trace }
      expect(page).to eq([ids.first(2), true, 2])
      store.delete_many(trace_ids: ids.slice(2, 2))
      expect(page).to eq([[], true, 2])
      expect(page).to eq([[ids.last], false, 1])
    end

    it 'keeps the same position after rejected, deferred and interrupted work' do
      ids = Array.new(3) { add_trace }
      [nil, false, { success: false }, { deferred: true }, { error: 'interrupted' }].each do |failure|
        result = store.maintenance_slice(kind: :decay, limit: 2) do |traces, **|
          expect(traces.map { |row| row[:trace_id] }).to eq(ids.first(2))
          failure
        end
        expect(result).to equal(failure)
      end
      expect do
        store.maintenance_slice(kind: :decay, limit: 2) { raise IOError, 'interrupted' }
      end.to raise_error(IOError)
      expect(page).to eq([ids.first(2), true, 2])
    end

    it 'keeps a newer cursor when an earlier callback returns after the cycle wrapped' do
      ids = Array.new(3) { add_trace }
      result = store.maintenance_slice(kind: :decay, limit: 1) do |traces, **|
        expect(traces.first).to be_frozen
        expect(page).to eq([ids.first(2), true, 2])
        expect(page).to eq([[ids.last], false, 1])
        :finished
      end
      expect(result).to eq(:finished)
      expect(page(limit: 1)).to eq([[ids.first], true, 1])
    end
  end

  context 'with a live SQLite store' do
    include_context 'with local memory SQLite'

    let(:rows) { Legion::Data::Model::Local::Memory::Trace.on(database: db).where(partition_id: 'sample') }

    it 'returns matching immutable versions and only uncached physical IDs' do
      first, second = Array.new(2) { add_trace }
      store.flush
      other = store_class.new(partition_id: 'sample')
      arrived = add_trace(target: other)
      other.flush
      physical = rows.select_hash(:trace_id, :id)
      requested = [[physical.fetch(second), second], [physical.fetch(arrived), arrived], [physical.fetch(first), first]]
      records, absent = store.maintenance_records(rows: requested)
      expect(records.map { |row| row[:trace_id] }).to eq([second, first])
      expect(records).to all(be_frozen)
      expect(records.first.version).to equal(store.trace(trace_id: second).version)
      expect(absent).to eq([physical.fetch(arrived)])
      expect(store.maintenance_records(rows: [[physical.fetch(first) + 100, first]])).to eq([[], []])
      expect(store.count).to eq(2)
    end

    it 'leaves staged changes and both ends of a pending link untouched' do
      dirty, deleted, left, right, clean = Array.new(5) { add_trace }
      store.flush
      selected = rows.order(:id).select_map(%i[id trace_id])
      store.write_trace(trace: store.trace(trace_id: dirty).merge(confidence: 0.71))
      store.delete_trace(trace_id: deleted)
      store.record_coactivation!(trace_id_a: left, trace_id_b: right)
      records, absent = store.maintenance_records(rows: selected)
      expect(records.map { |row| row[:trace_id] }).to eq([clean])
      expect(absent).to be_empty
      expect(store.pending_changes?).to be(true)
      expect(store.trace(trace_id: dirty)).to include(confidence: 0.71)
      expect(rows.count).to eq(5)
    end
  end
end
