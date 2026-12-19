# frozen_string_literal: true

require 'sequel'
require 'sequel/extensions/migration'

RSpec.shared_context 'with local memory SQLite' do
  let(:db) { Sequel.sqlite }

  before do
    path = File.expand_path('../../../../../../lib/legion/extensions/agentic/memory/trace/local_migrations', __dir__)
    Sequel::TimestampMigrator.new(db, path).run
    stub_const('Legion::Data::Local', Module.new)
    allow(Legion::Data::Local).to receive(:connected?).and_return(true)
    allow(Legion::Data::Local).to receive(:connection).and_return(db)
    Legion::Extensions::Agentic::Memory::Trace.reset_store!
  end

  after do
    Legion::Extensions::Agentic::Memory::Trace.reset_store!
    db.disconnect
  end
end
