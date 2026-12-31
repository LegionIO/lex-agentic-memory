# frozen_string_literal: true

require 'digest/sha2'
require 'time'
require 'legion/extensions/agentic/memory/trace/storage'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Diagnostic rows have a reserved local partition and type. No
            # person, message, caller path or stack frame enters the payload.
            class ErrorStore
              include Legion::Data::Helper

              FIELDS = %i[level component operation fault_class].freeze
              COUNTERS = %i[first_at last_at count].freeze

              def initialize(config:, **)
                owner = Legion::JSON.dump(['operational', config[:tenant_id], config[:agent_id].to_s])
                @partition = "memory:operations:#{Digest::SHA256.hexdigest(owner)}"
                @settings = config.slice(:agent_id, :tenant_id).transform_values(&:dup).freeze
                @database = Legion::Extensions::Agentic::Memory::Trace.local_database
              end

              def current?(config:, **)
                @settings == config.slice(:agent_id, :tenant_id) && (!@database || (local_data_connected? && @database.equal?(local_data_connection)))
              end

              def persistent?(**)
                !@database.nil?
              end

              def key(fields:, **)
                Digest::SHA256.hexdigest(Legion::JSON.dump([@partition, *fields.values_at(*FIELDS)]))
              end

              def persist(entries:, config:, **)
                scoped = current_rows
                limits = config[:quota]
                Legion::Extensions::Agentic::Memory::Validation.quota!(quota: limits)
                capacity = [limits[:max_traces], config[:error_tracer][:cleanup_threshold]].min
                @database.transaction(mode: :immediate) do
                  count = scoped.count
                  bytes = scoped.sum(Sequel.function(:length, Sequel.cast(:content, :blob))).to_i
                  dropped = 0
                  rejected = 0
                  entries.each do |id, fields|
                    row = scoped.where(trace_id: id)
                    prior = row.get(:content)
                    data = merge_counts(prior: prior, fields: fields)
                    payload = Legion::JSON.dump(data)
                    projected = bytes + payload.bytesize - prior.to_s.bytesize
                    if (!prior && count >= capacity) || projected > limits[:max_bytes]
                      dropped += fields[:count]
                      rejected += 1
                      next
                    end

                    if prior
                      raise IOError, 'fault counter update failed' unless row.update(content: payload, unresolved: true) == 1
                    else
                      scoped.insert(trace_id: id, partition_id: @partition, trace_type: 'operational_fault', origin: 'operational',
                                    domain_tags: '[]', content: payload, created_at: Time.at(data[:first_at]).utc.iso8601(6),
                                    strength: 0.0, peak_strength: 0.0, base_decay_rate: 0.0, unresolved: true)
                      raise IOError, 'fault counter insert failed' if row.empty?

                      count += 1
                    end
                    bytes = projected
                  end
                  { processed: entries.size, dropped: dropped, rejected: rejected }
                end
              end

              def recover(fault_id:, count:, **)
                return false unless fault_id.is_a?(String) && fault_id.match?(/\A[0-9a-f]{64}\z/)
                return false unless count.is_a?(Integer) && count.positive?

                row = current_rows.where(trace_id: fault_id, unresolved: true)
                prior = row.get(:content)
                data = Legion::JSON.load(prior) if prior
                return false unless data.is_a?(Hash) && data[:count] == count && key(fields: data) == fault_id

                row.where(content: prior).update(unresolved: false) == 1
              end

              def recent(limit:, **)
                latest = Sequel.function(:json_extract, :content, '$.last_at')
                current_rows.order(Sequel.desc(latest), Sequel.desc(:id)).limit(limit).filter_map do |row|
                  data = Legion::JSON.load(row[:content])
                  next unless data.is_a?(Hash) && key(fields: data) == row[:trace_id]
                  next unless COUNTERS.all? { |field| data[field].is_a?(Integer) }

                  data.slice(*FIELDS, :count, :first_at, :last_at).merge(fault_id: row[:trace_id], resolved: !row[:unresolved])
                end
              end

              private

              def current_rows
                unless persistent? && @database.equal?(Legion::Extensions::Agentic::Memory::Trace.local_database) && !@database.in_transaction?
                  raise IOError, 'fault store is unavailable'
                end

                Legion::Data::Model::Local::Memory::Trace.on(database: @database)
                                                         .where(partition_id: @partition, trace_type: 'operational_fault', origin: 'operational')
              end

              def merge_counts(prior:, fields:)
                fields = fields.slice(*FIELDS, *COUNTERS)
                return fields unless prior

                data = Legion::JSON.load(prior)
                unless data.is_a?(Hash) && data.slice(*FIELDS) == fields.slice(*FIELDS) &&
                       COUNTERS.all? { |field| data[field].is_a?(Integer) }
                  raise IOError, 'invalid operational aggregate'
                end

                fields.merge(count: data[:count] + fields[:count], first_at: [fields[:first_at], data[:first_at]].min,
                             last_at: [fields[:last_at], data[:last_at]].max)
              end
            end
          end
        end
      end
    end
  end
end
