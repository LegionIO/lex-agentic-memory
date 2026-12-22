# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Agentic::Memory::Diary do
  let(:database) { Sequel.sqlite }
  let(:client) { Legion::Extensions::Agentic::Memory::Diary::Client.new(agent_id: 'one') }
  let(:store) { Legion::Extensions::Agentic::Memory::Diary::Helpers::DiaryStore.new(agent_id: 'one') }

  before do
    path = Legion::Data::Local.registered_migrations.fetch(:diary)
    Sequel::TimestampMigrator.new(database, path).run
    allow(Legion::Data::Local).to receive(:connected?).and_return(true)
    allow(Legion::Data::Local).to receive(:connection).and_return(database)
  end

  after { database.disconnect }

  it 'uses the migrated model and applies the original read and search defaults' do
    201.times { |i| store.write(session_id: 'session', content: "item #{i}") }
    expect(Legion::Data::Model::Local::Memory::DiaryEntry.table_name).to eq(:memory_diary_entries)
    expect(described_class.read(agent_id: 'one').size).to eq(20)
    expect(client.search_diary(query: 'item')[:count]).to eq(20)
    expect(store.read(limit: 300).size).to eq(200)
    expect(described_class.search(agent_id: 'one', query: 'item', limit: 300).size).to eq(200)
  end

  it 'honors a partial override on existing clients, explicit limits and extra keyword context' do
    3.times { |i| client.write_diary(session_id: 'session', content: "item #{i}") }
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { diary: { default_limit: 1, max_limit: 2 } } } }) do
      expect(client.read_diary[:count]).to eq(1)
      expect(client.search_diary(query: 'item', limit: 30)[:count]).to eq(2)
      expect(described_class.read(agent_id: 'one', context: :extra).size).to eq(1)
      expect(described_class.search(query: 'item', agent_id: 'one', context: :extra).size).to eq(1)
      expect(store.read(limit: 30).size).to eq(2)
      expect(store.search(query: 'item', limit: 0)).to be_empty
      expect(store.search(query: 'item').size).to eq(1)
    end
    expect(client.read_diary[:count]).to eq(3)
    expect(store.search(query: 'item').size).to eq(3)
  end

  it 'limits Unicode text by character count on new writes and never rewrites history' do
    store.write(session_id: 'session', content: 'unchanged')
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { diary: { max_content_size: 2 } } } }) do
      described_class.write(session_id: 'session', agent_id: 'one', content: '日本語', context: :extra)
      client.write_diary(session_id: 'session', content: '再読中')
      expect(store.read.map { |entry| entry[:content] }).to eq(%w[unchanged 日本 再読])
    end
    expect(store.read.last[:content]).to eq('再読')
  end

  it 'keeps explicit zero limits without passing an unbounded limit to SQL' do
    store.write(session_id: 'session', content: 'example')
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { diary: { default_limit: 0 } } } }) do
      expect(store.read).to be_empty
      expect(client.search_diary(query: 'example')[:count]).to eq(0)
      expect(client.read_diary(limit: 1)[:count]).to eq(1)
    end
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { diary: { max_limit: 0, max_content_size: 0 } } } }) do
      expect(client.read_diary(limit: 1)[:count]).to eq(0)
      expect(store.search(query: 'example', limit: 1)).to be_empty
      store.write(session_id: 'session', content: 'redacted')
    end
    expect(store.read.last[:content]).to eq('')
    expect { store.read(limit: -1) }.to raise_error(ArgumentError, /diary.limit/)
  end

  it 'follows the active agent on unbound clients while keeping explicit owners isolated' do
    unbound = Legion::Extensions::Agentic::Memory::Diary::Client.new
    client.write_diary(session_id: 'one', content: 'private')
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { agent_id: 'one' } } }) do
      expect(unbound.read_diary[:count]).to eq(1)
    end
    Legion::Settings.with_overlay(extensions: { agentic: { memory: { agent_id: 'two' } } }) do
      expect(unbound.read_diary[:count]).to eq(0)
      expect(client.read_diary[:count]).to eq(1)
    end
  end
end
