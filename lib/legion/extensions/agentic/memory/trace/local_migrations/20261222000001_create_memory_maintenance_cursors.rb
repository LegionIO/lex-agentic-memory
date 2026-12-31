# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:memory_maintenance_cursors) do
      String :partition_id, null: false
      String :kind, null: false
      Integer :last_id
      Integer :high_water
      Integer :last_advance, null: false, default: 0
      primary_key %i[partition_id kind]
    end
  end
end
