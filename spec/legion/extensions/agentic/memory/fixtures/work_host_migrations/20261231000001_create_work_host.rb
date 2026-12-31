# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:gaia_minds) do
      String :agent_key, null: false
      String :owner_key, null: false
      Integer :revision, null: false, default: 0
      String :snapshot, text: true, null: false
      TrueClass :pending, null: false, default: false
      TrueClass :blocked, null: false, default: false
      Integer :updated_at, null: false
      Integer :work_due
      primary_key %i[agent_key owner_key]
    end
  end
end
