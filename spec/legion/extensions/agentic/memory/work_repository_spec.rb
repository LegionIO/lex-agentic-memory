# frozen_string_literal: true

require 'sequel'
require 'tmpdir'
require 'legion/json'
require 'legion/data/local'
require 'legion/extensions/agentic/memory/work_repository'

RSpec.describe Legion::Extensions::Agentic::Memory::WorkRepository do
  let(:agent) { 'a' * 64 }
  let(:owner) { 'b' * 64 }
  let(:generation) { 'c' * 64 }
  let(:table) { MemoryWorkHost::Mind.on }
  let(:store) { store_class.new(agent_key: agent) }

  # Minimal host with a real named local model and a checked codec. The
  # repository owns all queue selection, scheduling and revision checks.
  let(:store_class) do
    Class.new do
      include Legion::Extensions::Agentic::Memory::WorkRepository

      def initialize(agent_key:, **)
        @minds = MemoryWorkHost::Mind
        @agent_key = agent_key
      end

      def insert_state!(state:, **)
        persist_state!(state: state, row: nil, owner: state.fetch(:owner))
      end

      private

      def decode_snapshot(row:)
        state = Legion::JSON.load(row.fetch(:snapshot))
        return state if state[:owner] == row[:owner_key]

        raise Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot, 'invalid owner'
      rescue Legion::JSON::ParseError
        raise Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot, 'invalid snapshot', cause: nil
      end

      def encode_snapshot(state:, owner:)
        raise IOError, 'invalid update' unless state[:owner] == owner && state[:contexts].is_a?(Array)

        Legion::JSON.dump(state)
      end
    end
  end

  around do |example|
    Dir.mktmpdir('memory-work-host') do |directory|
      Legion::Data::Local.shutdown
      Legion::Data::Local.setup(database: File.join(directory, 'work.sqlite3'))
      Legion::Data::Local.register_migrations(name: :memory_work_host, path: File.join(__dir__, 'fixtures/work_host_migrations'))
      require 'legion/extensions/agentic/memory/fixtures/work_host'
      example.run
    ensure
      Legion::Data::Local.shutdown
    end
  end

  def seed(key: owner, agent_key: agent, contexts: [{ pending: true }], **)
    target = store_class.new(agent_key: agent_key)
    target.insert_state!(state: { generation: generation, owner: key, contexts: contexts })
    table.where(agent_key: agent_key, owner_key: key)
  end

  private :seed

  it 'preserves the four local work operations and native query with extensible keyword contracts' do
    expect(described_class.public_instance_methods(false)).to contain_exactly(:prepare_next, :reserve_work, :current_work?, :finish_work, :work_rows)
    described_class.public_instance_methods(false).each do |name|
      kinds = described_class.instance_method(name).parameters.map(&:first)
      expect(kinds).to include(:keyrest)
      expect(kinds & %i[req opt rest]).to be_empty
    end
  end

  it 'preserves the genuine work query used by existing owner and due-work readers' do
    seed(contexts: [{ pending: true, work_due: 10 }])
    seed(key: 'd' * 64).update(blocked: true)
    seed(agent_key: 'e' * 64)
    expect(store.work_rows.where(pending: true).select_map(:owner_key)).to eq([owner])
    expect(store.work_rows.where(Sequel[:work_due] <= 10).get(:owner_key)).to eq(owner)
    expect(store.work_rows.where(Sequel[:owner_key] > 'a').order(:owner_key).get(:owner_key)).to eq(owner)
  end

  it 'selects the oldest eligible owner, breaks ties deterministically and does only one preparation' do
    other = seed(key: 'd' * 64)
    mine = seed
    table.update(updated_at: 4)
    seed(agent_key: 'e' * 64).update(updated_at: 0)
    seed(key: 'f' * 64).update(updated_at: 0, blocked: true)
    result = store.prepare_next(extra_context: true) do |state|
      expect(state[:owner]).to eq(owner)
      state[:contexts].first[:pending] = false
      { status: :prepared }
    end
    expect(result).to eq(status: :prepared)
    expect(mine.first).to include(revision: 1, pending: false, work_due: nil)
    expect(other.first).to include(revision: 0, pending: true)
    expect(table.where(updated_at: 0).select_map(:revision)).to eq([0, 0])
  end

  it 'orders due work first and projects the earliest remaining context independently of pending preparation' do
    row = seed(contexts: [{ work_due: 60, pending: false }, { work_due: 30, pending: true }])
    seed(key: 'd' * 64, contexts: [{ work_due: 40, pending: false }]).update(updated_at: 0)
    seed(agent_key: 'e' * 64, contexts: [{ work_due: 1, pending: false }])
    expect(store.reserve_work(now: 29) { raise 'early' }).to be_nil

    claim = store.reserve_work(now: 50) do |state|
      state[:contexts].last.merge!(work_due: 170, lease: 'claim')
      { owner: state[:owner], lease: 'claim' }
    end
    expect(claim).to eq(owner: owner, lease: 'claim')
    expect(row.first).to include(revision: 1, pending: true, work_due: 60)
    expect(Legion::JSON.load(row.get(:snapshot))[:contexts].last[:lease]).to eq('claim')
  end

  it 'rotates across both eligible queues and skips a busy owner without changing their work' do
    busy = seed
    preparation = 'd' * 64
    initiative = 'e' * 64
    seed(key: preparation)
    seed(key: initiative, contexts: [{ work_due: 10, pending: false }])
    seed(key: 'f' * 64, contexts: [{ work_due: 20, pending: false }])
    cursor = owner
    results = Array.new(4) do
      cursor = store.prepare_next(due_by: 10, exclude_owners: [owner], after_owner: cursor) do |state|
        state.fetch(:owner)
      end
    end
    expect(results).to eq([preparation, initiative, preparation, initiative])
    expect(busy.first).to include(pending: true, revision: 0)
    expect(store.prepare_next(exclude_owners: [owner, preparation]) { raise 'not a preparation' }).to be_nil
  end

  it 'quarantines the corrupt revision of a combined selection while preserving a different owner' do
    bad = seed(contexts: [{ pending: true, work_due: 0 }]).update(snapshot: '{broken', updated_at: 0)
    expect(bad).to eq(1)
    healthy = seed(key: 'd' * 64, contexts: [{ pending: false, work_due: 5 }])
    expect(store).to receive(:handle_exception).once
    expect(store.prepare_next(due_by: 5) { |state| state[:owner] }).to eq('d' * 64)
    expect(table.where(owner_key: owner).first).to include(pending: false, work_due: nil, revision: 0)
    expect(healthy.first).to include(work_due: 5, revision: 1)
  end

  it 'preserves the exact revision and timestamp when a pending or due attempt makes no change' do
    row = seed(contexts: [{ pending: true, work_due: 10 }])
    row.update(updated_at: 1, revision: 2)
    original = row.first
    3.times do
      expect(store.prepare_next { nil }).to be_nil
      expect(store.prepare_next(due_by: 10) { nil }).to be_nil
      expect(store.reserve_work(now: 10) { nil }).to be_nil
    end
    expect(row.first).to eq(original)
    expect(store.prepare_next { :accepted }).to eq(:accepted)
    expect(row.first).to include(revision: 3)
  end

  it 'repairs divergent scheduling flags and preserves changed snapshots even when no work is returned' do
    row = seed(contexts: [{ pending: true, work_due: 10 }])
    row.update(pending: false, work_due: 5)
    expect(store.reserve_work(now: 5) { nil }).to be_nil
    expect(row.first).to include(revision: 1, pending: true, work_due: 10)
    store.prepare_next do |state|
      state[:contexts].first[:attempt] = 1
      nil
    end
    expect(row.first).to include(revision: 2)
    expect(Legion::JSON.load(row.get(:snapshot))[:contexts].first[:attempt]).to eq(1)
  end

  it 'commits retry timing even without a claim and keeps a live lease across a new store instance' do
    row = seed(contexts: [{ pending: false, work_due: 0 }])
    expect(store.reserve_work(now: 10) do |state|
      state[:contexts].first[:work_due] = 70
      nil
    end).to be_nil
    expect(row.first).to include(work_due: 70, revision: 1)
    resumed = store_class.new(agent_key: agent)
    expect(resumed.reserve_work(now: 69) { raise 'early' }).to be_nil
    resumed.reserve_work(now: 70) { |state| state[:contexts].first.merge!(work_due: 190, lease: 'first') }
    expect(store.reserve_work(now: 189) { raise 'still leased' }).to be_nil
    store.reserve_work(now: 190) { |state| state[:contexts].first.merge!(work_due: 310, lease: 'next') }
    expect(resumed.current_work?(owner: owner, generation: generation) { |state| state[:contexts].first[:lease] == 'first' }).to be(false)
    expect(row.first).to include(work_due: 310, revision: 3)
  end

  it 'checks a fresh generation and epoch, committing only the accepted completion' do
    row = seed(contexts: [{ pending: false, work_due: 20, work_epoch: 2 }])
    prior = row.first
    expect(store.current_work?(owner: owner, generation: 'stale') { raise 'wrong generation' }).to be(false)
    expect(store.finish_work(owner: owner, generation: 'stale') { raise 'wrong generation' }).to be_nil
    expect(store.finish_work(owner: owner, generation: generation) do |state|
      state[:contexts].first[:pending] = true
      next unless state[:contexts].first[:work_epoch] == 1

      raise 'stale epoch'
    end).to be_nil
    expect(row.first).to eq(prior)
    result = store.finish_work(owner: owner, generation: generation) do |state|
      state[:contexts].first.delete(:work_due)
      { status: :complete }
    end
    expect(result).to eq(status: :complete)
    expect(row.first).to include(work_due: nil, pending: false, revision: 1)
  end

  it 'never decodes a tombstone or recreates a missing owner on a late completion' do
    row = seed(contexts: [{ pending: true, work_due: 0 }])
    row.update(blocked: true, snapshot: '{}')
    expect(store.prepare_next { raise 'blocked' }).to be_nil
    expect(store.reserve_work(now: 40) { raise 'blocked' }).to be_nil
    expect(store.current_work?(owner: owner, generation: generation) { raise 'blocked' }).to be(false)
    expect(store.finish_work(owner: owner, generation: generation) { raise 'blocked' }).to be_nil
    expect(row.get(:snapshot)).to eq('{}')
    row.delete
    expect(store.finish_work(owner: owner, generation: generation) { raise 'missing' }).to be_nil
    expect(table.count).to eq(0)
  end

  it 'rejects invalid updates and never overwrites an acknowledged concurrent revision' do
    row = seed
    before = row.first
    expect do
      store.finish_work(owner: owner, generation: generation) do |state|
        state[:owner] = 'different'
        true
      end
    end.to raise_error(IOError, 'invalid update')
    expect(row.first).to eq(before)
    expect do
      store.prepare_next do |state|
        row.update(revision: 9)
        state[:contexts].first[:pending] = false
      end
    end.to raise_error(IOError, /concurrent/)
    expect(row.first).to eq(before.merge(revision: 9))
  end

  it 'quarantines only the failed queue while preserving acknowledged edits and suppressing raw error details' do
    bad = seed(contexts: [{ pending: true, work_due: 0 }])
    healthy = seed(key: 'd' * 64, contexts: [{ pending: false, work_due: 1 }])
    before = bad.first
    expect(store).to receive(:handle_exception) do |error, level:, operation:|
      expect(error.message).not_to include('private marker')
      expect(error.cause).to be_nil
      expect(level).to eq(:warn)
      expect(operation).to eq('gaia.mind.quarantine')
    end
    result = store.reserve_work(now: 2) do |state|
      if state[:owner] == owner
        bad.update(snapshot: 'acknowledged native edit')
        raise Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot, 'private marker'
      end
      state[:contexts].first[:work_due] = 100
      :reserved
    end
    expect(result).to eq(:reserved)
    expect(bad.first).to eq(before.merge(work_due: nil, snapshot: 'acknowledged native edit'))
    expect(healthy.first).to include(work_due: 100, revision: 1)
  end

  it 'does not suppress a newer revision after a failed reservation' do
    row = seed
    allow(store).to receive(:handle_exception)
    attempts = 0
    store.prepare_next do |state|
      attempts += 1
      if attempts == 1
        row.update(revision: 1)
        raise Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot
      end
      state[:contexts].first[:pending] = false
    end
    expect(attempts).to eq(2)
    expect(row.first).to include(revision: 2, pending: false)
  end

  it 'applies the current scan budget to both work queues and ignores caller overrides' do
    settings = { work_repository: { max_pending_scan: 1 } }
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(agentic: { memory: settings })
    seed(key: 'a' * 64, contexts: [{ pending: true, work_due: 0 }]).update(snapshot: '{broken', updated_at: 0)
    healthy = seed(contexts: [{ pending: true, work_due: 1 }])
    expect(store).to receive(:handle_exception).twice
    expect(store.prepare_next(max_pending_scan: 8) { raise 'scan exceeded' }).to be_nil
    expect(healthy.get(:pending)).to be(true)
    settings[:work_repository][:max_pending_scan] = 2
    expect(store.reserve_work(now: 2) { :reserved }).to eq(:reserved)
    expect(healthy.get(:revision)).to eq(1)
  end

  it 'caps the number of corrupt rows scanned per attempt and resumes on the next call' do
    8.times { |index| seed(key: index.to_s * 64).update(updated_at: 0, snapshot: '{broken') }
    healthy = seed
    expect(store).to receive(:handle_exception).exactly(8).times
    expect(store.prepare_next { raise 'scan limit exceeded' }).to be_nil
    expect(healthy.get(:pending)).to be(true)
    expect(store.prepare_next { :prepared }).to eq(:prepared)
  end

  it 'propagates operational and programming failures without erasing acknowledged edits or quarantining healthy work' do
    row = seed
    before = row.first
    expect(store).not_to receive(:handle_exception)
    [IOError, NoMethodError].each do |error|
      expect do
        store.prepare_next do
          row.update(updated_at: 1)
          raise error, 'transient'
        end
      end.to raise_error(error)
      expect(row.first).to eq(before.merge(updated_at: 1))
    end
  end
end
