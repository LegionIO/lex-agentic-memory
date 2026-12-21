# frozen_string_literal: true

require 'sequel'

RSpec.shared_context 'with shared memory SQL' do
  # Build an in-memory SQLite database that mirrors the shared memory_traces +
  # memory_associations tables so all Sequel queries run without a real Postgres.
  let(:db) do
    d = Sequel.sqlite
    d.create_table(:memory_traces) do
      primary_key :id
      String  :trace_id, size: 36, unique: true
      String  :agent_id, size: 64, null: false, default: 'test-agent'
      String  :tenant_id, size: 64
      String  :trace_type, null: false
      String  :content, text: true, null: false
      Float   :significance, default: 0.5
      Float   :confidence, default: 0.5
      String  :associations, text: true
      String  :domain_tags, text: true
      Float   :strength, default: 1.0
      Float   :peak_strength, default: 1.0
      Float   :base_decay_rate, default: 0.02
      Float   :emotional_valence, default: 0.0
      Float   :emotional_intensity, default: 0.0
      String  :origin
      String  :source_agent_id
      String  :storage_tier, default: 'hot'
      DateTime :last_reinforced
      DateTime :last_decayed
      Integer :reinforcement_count, default: 0
      TrueClass :unresolved, default: false
      TrueClass :consolidation_candidate, default: false
      String  :parent_trace_id, size: 36
      String  :encryption_key_id
      String  :partition_id
      String  :child_trace_ids, text: true
      DateTime :created_at
      DateTime :accessed_at
    end
    d.create_table(:memory_associations) do
      primary_key :id
      String  :trace_id_a, size: 36, null: false
      String  :trace_id_b, size: 36, null: false
      Integer :coactivation_count, default: 1, null: false
      TrueClass :linked, default: false, null: false
      String :tenant_id, size: 64
      DateTime :created_at
      DateTime :updated_at
      unique %i[trace_id_a trace_id_b]
    end
    d
  end

  # Use the actual Data classes. Each example gets a new SQLite schema.
  around do |example|
    database = db
    original = Sequel::Model.db
    Sequel::Model.db = database
    require 'legion/data/models/memory/trace'
    require 'legion/data/models/memory/association'
    models = [Legion::Data::Model::Memory::Trace, Legion::Data::Model::Memory::Association]
    previous = models.to_h { |model| [model, model.dataset] }
    models.each { |model| model.set_dataset(database.from(model.table_name)) }
    Legion::Settings.with_overlay(data: { connected: true }) { example.run }
  ensure
    previous&.each { |model, relation| model.set_dataset(relation) }
    Sequel::Model.db = original if original
    database&.disconnect
  end

  before { allow(Legion::Data::Connection).to receive(:sequel).and_return(db) }
end
