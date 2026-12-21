# frozen_string_literal: true

require 'securerandom'
require 'legion/data/local'
require 'legion/data/helper'
require 'legion/json'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/trace/storage_error'

# Direct clients and runners also need the diary schema before their first write.
Legion::Data::Local.register_migrations(name: :diary, path: File.expand_path('../local_migrations', __dir__))

module Legion
  module Extensions
    module Agentic
      module Memory
        module Diary
          module Helpers
            class DiaryStore
              include Legion::Data::Helper

              def initialize(agent_id: nil, **)
                agent_id = Legion::Extensions::Agentic::Memory.settings[:agent_id] if agent_id.nil?
                Legion::Extensions::Agentic::Memory::Validation.identifier!(value: agent_id, name: :agent_id)
                @agent_id = agent_id.to_s.dup.freeze
              end

              attr_reader :agent_id

              def write(session_id:, content:, tags: [], metadata: {}, **)
                return nil unless db_ready?

                max_size = Legion::Extensions::Agentic::Memory.settings[:diary][:max_content_size]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: max_size, name: 'diary.max_content_size', range: 0..)
                entry_id = SecureRandom.uuid
                now = Time.now.utc
                row = {
                  entry_id:   entry_id,
                  agent_id:   @agent_id,
                  session_id: session_id,
                  content:    sanitize(content.to_s[0...max_size]),
                  tags:       tags.is_a?(Array) ? Legion::JSON.dump(tags) : '[]',
                  metadata:   metadata.is_a?(Hash) ? Legion::JSON.dump(metadata) : '{}',
                  created_at: now
                }
                Legion::Data::Model::Local::Memory::DiaryEntry.on(database: local_data_connection).insert(row)
                entry_id
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_write)
                nil
              end

              def read(limit: Legion::Extensions::Agentic::Memory.settings[:diary][:default_limit], since: nil, **)
                return [] unless db_ready?

                maximum = Legion::Extensions::Agentic::Memory.settings[:diary][:max_limit]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: limit, name: 'diary.limit', range: 0..)
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: maximum, name: 'diary.max_limit', range: 0..)
                effective_limit = [limit, maximum].min
                return [] if effective_limit.zero?

                ds = Legion::Data::Model::Local::Memory::DiaryEntry.on(database: local_data_connection).where(agent_id: @agent_id)
                ds = ds.order(Sequel.asc(:created_at)).limit(effective_limit)
                ds = ds.where { created_at >= since } if since
                ds.all.map { |row| deserialize(row) }
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_read)
                []
              end

              def search(query:, limit: Legion::Extensions::Agentic::Memory.settings[:diary][:default_limit], **)
                return [] unless db_ready?
                return [] if query.nil? || query.strip.empty?

                maximum = Legion::Extensions::Agentic::Memory.settings[:diary][:max_limit]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: limit, name: 'diary.limit', range: 0..)
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: maximum, name: 'diary.max_limit', range: 0..)
                effective_limit = [limit, maximum].min
                return [] if effective_limit.zero?

                ds = Legion::Data::Model::Local::Memory::DiaryEntry.on(database: local_data_connection).where(agent_id: @agent_id)
                                                                   .where(Sequel.like(:content, "%#{sanitize(query)}%"))
                                                                   .order(Sequel.desc(:created_at))
                                                                   .limit(effective_limit)
                ds.all.map { |row| deserialize(row) }
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_search)
                []
              end

              def get(entry_id, **)
                return nil unless db_ready?

                row = Legion::Data::Model::Local::Memory::DiaryEntry.on(database: local_data_connection).where(agent_id: @agent_id, entry_id: entry_id).first
                row ? deserialize(row) : nil
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_get)
                nil
              end

              def delete(entry_id, **)
                return false unless db_ready?

                Legion::Data::Model::Local::Memory::DiaryEntry.on(database: local_data_connection).where(agent_id: @agent_id, entry_id: entry_id).delete
                true
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_delete)
                false
              end

              def count(**)
                return 0 unless db_ready?

                Legion::Data::Model::Local::Memory::DiaryEntry.on(database: local_data_connection).where(agent_id: @agent_id).count
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_count)
                0
              end

              def db_ready?(**)
                return false unless local_data_connected?

                database = local_data_connection
                return false unless database

                require 'legion/extensions/agentic/memory/diary/models/diary_entry'
                Legion::Data::Model::Local::Memory::DiaryEntry.on(database: database).select(:entry_id, :agent_id).columns!
                true
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_readiness)
                false
              end

              private

              def deserialize(row)
                {
                  entry_id:   row[:entry_id],
                  agent_id:   row[:agent_id],
                  session_id: row[:session_id],
                  content:    row[:content],
                  tags:       parse_json_array(row[:tags]),
                  metadata:   parse_json_hash(row[:metadata]),
                  created_at: row[:created_at]
                }
              end

              def parse_json_array(raw)
                return [] if raw.nil? || raw.to_s.strip.empty?

                result = Legion::JSON.load(raw)
                result.is_a?(Array) ? result : []
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_parse_json_array)
                []
              end

              def parse_json_hash(raw)
                return {} if raw.nil? || raw.to_s.strip.empty?

                result = Legion::JSON.load(raw)
                result.is_a?(Hash) ? result : {}
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_diary_parse_json_hash)
                {}
              end

              def sanitize(value)
                return value unless value.is_a?(String)

                value.delete("\x00")
              end
            end
          end
        end
      end
    end
  end
end
