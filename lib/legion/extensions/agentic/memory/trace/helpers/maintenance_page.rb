# frozen_string_literal: true

require 'legion/data/helper'
require 'legion/extensions/agentic/memory/validation'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Scan physical IDs before applying ownership and eligibility filters.
            # A protected page still advances, and appends wait for the next pass.
            class MaintenancePage
              include Legion::Data::Helper

              attr_reader :ids

              def self.last_advance(database:, partition_id:, kind:, **)
                require 'legion/extensions/agentic/memory/trace/models/maintenance_cursor'

                cursors = Legion::Data::Model::Local::Memory::MaintenanceCursor.on(database: database)
                cursors.where(partition_id: partition_id.to_s, kind: kind.to_s).get(:last_advance).to_i
              end

              def initialize(database:, partition_id:, kind:, limit:, **)
                Legion::Extensions::Agentic::Memory::Validation.identifier!(value: partition_id, name: :partition_id)
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: limit, name: :local_batch_size)
                raise ArgumentError, 'invalid maintenance kind' unless %i[decay tier dream].include?(kind)

                require 'legion/extensions/agentic/memory/trace/models/trace'
                require 'legion/extensions/agentic/memory/trace/models/maintenance_cursor'

                @key = { partition_id: partition_id.to_s.dup.freeze, kind: kind.name }.freeze
                @cursors = Legion::Data::Model::Local::Memory::MaintenanceCursor.on(database: database)
                previous = @cursors.where(@key).first || {}
                @last_advance = previous.fetch(:last_advance, 0)
                traces = Legion::Data::Model::Local::Memory::Trace.on(database: database).where(partition_id: @key[:partition_id])
                @high_water = previous[:high_water] || traces.order(Sequel.desc(:id)).get(:id)
                traces = traces.where(Sequel[:id] > previous[:last_id]) if previous[:last_id]
                @ids = @high_water ? traces.where(Sequel[:id] <= @high_water).order(:id).limit(limit).select_map(:id).freeze : [].freeze
                @more = ids.size == limit && ids.last < @high_water
              end

              def more?(**) = @more

              # Keep the scheduling timestamp strictly increasing so it also
              # identifies stale pages across pass boundaries and clock changes.
              def advance!(before_id: nil, **)
                return false unless local_data_connected? && local_data_connection.equal?(@cursors.db)
                return true unless @high_water
                return false if before_id && (@key[:kind] != 'dream' || !ids.include?(before_id))

                @cursors.insert_conflict(target: %i[partition_id kind]).insert(@key) if @last_advance.zero?
                now = ::Process.clock_gettime(::Process::CLOCK_REALTIME, :microsecond)
                # Preserve the unreviewed suffix even on a short final page.
                position = before_id ? before_id - 1 : (ids.last if more?)
                @cursors.where(@key).where(last_advance: @last_advance).update(
                  last_id: position, high_water: position ? @high_water : nil, last_advance: [now, @last_advance + 1].max
                ) == 1
              end
            end
          end
        end
      end
    end
  end
end
