# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:memory_traces) do
      add_column :source_agent_id, String
    end
  end
end
