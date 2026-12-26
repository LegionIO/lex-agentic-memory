# frozen_string_literal: true

require 'logger'
require 'securerandom'
require 'stringio'
require 'tmpdir'
require 'legion/extensions/agentic/memory/trace/sqlite_context'
require 'legion/extensions/agentic/memory/trace/helpers/maintenance_page'

RSpec.describe Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenancePage do
  include_context 'with local memory SQLite'

  let(:rows) { Legion::Data::Model::Local::Memory::Trace.on(database: db) }

  def seed(count:, partition_id: 'default', **)
    Array.new(count) do
      rows.insert(trace_id: SecureRandom.uuid, trace_type: 'semantic', content: 'fixture', created_at: Time.now.utc, partition_id: partition_id)
    end
  end

  def page(database: db, partition_id: 'default', kind: :decay, limit: 2, **)
    described_class.new(database: database, partition_id: partition_id, kind: kind, limit: limit)
  end

  def advanced_at(database: db, partition_id: 'default', kind: :decay, **)
    described_class.last_advance(database: database, partition_id: partition_id, kind: kind)
  end

  it 'reads only bounded physical IDs and leaves traces untouched' do
    ids = seed(count: 5)
    before = rows.order(:id).all
    io = StringIO.new
    logger = Logger.new(io)
    db.loggers << logger
    batch = page
    expect(batch.ids).to eq(ids.first(2))
    expect(batch.advance!).to be(true)
    queries = io.string.lines.grep(/SELECT .*FROM [`"]memory_traces[`"]/i)
    expect(queries.size).to eq(2)
    expect(queries).to all(match(/SELECT [`"]id[`"] FROM/i))
    expect(queries.first).to include('LIMIT 1')
    expect(queries.last).to include('LIMIT 2')
    expect(queries.join).not_to match(/OFFSET|COUNT|content/i)
    expect(rows.order(:id).all).to eq(before)
  ensure
    db.loggers.delete(logger)
  end

  it 'keeps positions independent by partition and maintenance kind' do
    ids = seed(count: 3)
    other = seed(count: 3, partition_id: 'other')
    expect(page.advance!).to be(true)
    expect(page.ids).to eq(ids.last(1))
    expect(page(kind: :tier).ids).to eq(ids.first(2))
    expect(page(partition_id: 'other').ids).to eq(other.first(2))
    expect(advanced_at(kind: :tier)).to eq(0)
    expect(advanced_at(partition_id: 'other')).to eq(0)
  end

  it 'closes a pass at its original boundary despite appends and skips stale acknowledgements' do
    ids = seed(count: 3)
    first = page
    stale = page
    expect(first.more?).to be(true)
    expect(first.advance!).to be(true)
    stamp = advanced_at
    expect(stamp).to be_positive
    added = seed(count: 1)
    final = page
    expect(final.ids).to eq(ids.last(1))
    expect(final.more?).to be(false)
    expect(final.advance!).to be(true)
    expect(advanced_at).to be > stamp
    expect(stale.advance!).to be(false)
    expect(final.advance!).to be(false)
    expect(page(limit: 4).ids).to eq(ids + added)
  end

  it 'resets a deleted tail without writing a checkpoint for an empty partition' do
    expect(page.advance!).to be(true)
    expect(Legion::Data::Model::Local::Memory::MaintenanceCursor.on(database: db).count).to eq(0)
    ids = seed(count: 3)
    expect(page.advance!).to be(true)
    rows.where(id: ids.last).delete
    tail = page
    expect(tail.ids).to be_empty
    expect(tail.advance!).to be(true)
    expect(page.ids).to eq(ids.first(2))
  end

  it 'repeats unacknowledged pages after a transaction rolls back' do
    ids = seed(count: 4)
    db.transaction do
      expect(page.advance!).to be(true)
      raise Sequel::Rollback
    end
    expect(advanced_at).to eq(0)
    expect(page.ids).to eq(ids.first(2))
  end

  context 'after SQLite reconnects' do
    around do |example|
      Dir.mktmpdir('memory-cursor-') do |directory|
        @path = File.join(directory, 'memory.sqlite')
        example.run
      end
    end

    let(:db) { Sequel.sqlite(@path) }

    it 'lets a foreground WAL writer change the quota ranking before the timer deletes anything' do
      db.synchronize { |sqlite| sqlite.journal_mode = 'wal' }
      first, second = seed(count: 2)
      rows.where(id: first).update(confidence: 0.1)
      foreground = Sequel.sqlite(@path, timeout: 0)
      writer = Legion::Data::Model::Local::Memory::Trace.on(database: foreground)
      store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: 'default', selection: { trace_ids: [], quota_only: true })
      quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces: 1, eviction: :lowest_confidence)
      wake = -> { store.enforce_trace_limit!(quota: quota, batch_size: 1, scheduled: true) }

      allow(quota).to receive(:eviction_ids).and_wrap_original do |rank, **options, &candidates|
        selected = rank.call(**options, &candidates)
        expect(db.in_transaction?).to be(true)
        expect(selected).to eq([rows.where(id: first).get(:trace_id)])
        expect(writer.where(id: first).update(confidence: 0.9)).to eq(1)
        selected
      end
      expect(wake.call).to include(deferred: true, reason: :writer_busy, evicted: 0)
      expect(rows.order(:id).select_map(:id)).to eq([first, second])
      expect(rows.where(id: first).get(:confidence)).to eq(0.9)

      allow(quota).to receive(:eviction_ids).and_call_original
      expect(wake.call).to include(evicted: 1, within_limits: true)
      expect(rows.select_map(:id)).to eq([first])
    ensure
      foreground&.disconnect
    end

    it 'resumes on a new handle and rejects the old handle' do
      ids = seed(count: 4)
      expect(page.advance!).to be(true)
      stamp = advanced_at
      abandoned = page
      db.disconnect
      replacement = Sequel.sqlite(@path)
      allow(Legion::Data::Local).to receive(:connection).and_return(replacement)
      expect(abandoned.advance!).to be(false)
      expect(advanced_at(database: replacement)).to eq(stamp)
      expect(page(database: replacement).ids).to eq(ids.last(2))
    ensure
      replacement&.disconnect
    end
  end
end
