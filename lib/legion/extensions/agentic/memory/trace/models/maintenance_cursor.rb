# frozen_string_literal: true

require 'legion/data/local'
require 'legion/data/helper'

module Legion
  module Data
    module Model
      module Local
        module Memory
          extend Legion::Data::Helper

          class MaintenanceCursor < Sequel::Model(local_data_connection).Model(:memory_maintenance_cursors)
            include Legion::Logging::Helper
            extend Legion::Data::Model::Local
          end
        end
      end
    end
  end
end
