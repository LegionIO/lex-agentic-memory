# frozen_string_literal: true

Sequel.migration do
  up do
    # Empty arrays and absent parents cannot contain a deleted trace ID.
    references = Sequel.lit("associated_traces != '[]' OR child_ids != '[]' OR parent_id IS NOT NULL")
    add_index(:memory_traces, %i[partition_id parent_id], name: :memory_trace_references, where: references)

    # The oldest unprocessed agenda items must remain independently pageable
    # even when they have moved outside the current dream's evidence window.
    agenda = Sequel.lit(%q{trace_type = 'semantic' AND instr(content, '"dream_agenda"') > 0})
    scope = Sequel.lit("CASE WHEN json_valid(content) THEN json_extract(content, '$.dream_scope') END")
    add_index(:memory_traces, [:partition_id, scope, :created_at], name: :memory_trace_agenda, where: agenda)
  end

  down do
    drop_index(:memory_traces, [], name: :memory_trace_agenda)
    drop_index(:memory_traces, [], name: :memory_trace_references)
  end
end
