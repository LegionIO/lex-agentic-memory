# frozen_string_literal: true

require 'legion/extensions/agentic/memory/diary/helpers/diary_store'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Diary
          module Runners
            module Diary
              extend self
              include Legion::Logging::Helper

              def write_diary(session_id:, content:, tags: [], metadata: {}, store: nil, **)
                s = store || diary_store
                entry_id = s.write(session_id: session_id, content: content, tags: tags, metadata: metadata)
                if entry_id
                  log.debug("[diary] wrote entry=#{entry_id} agent=#{s.agent_id} session=#{session_id}")
                  { success: true, entry_id: entry_id }
                else
                  { success: false, error: 'diary store not available' }
                end
              end

              def read_diary(limit: Legion::Extensions::Agentic::Memory.settings[:diary][:default_limit], since: nil, store: nil, **)
                s = store || diary_store
                return { success: false, error: 'diary store not available' } unless s.db_ready?

                entries = s.read(limit: limit, since: since)
                log.debug("[diary] read #{entries.size} entries for agent=#{s.agent_id}")
                { success: true, entries: entries, count: entries.size }
              end

              def search_diary(query:, limit: Legion::Extensions::Agentic::Memory.settings[:diary][:default_limit], store: nil, **)
                s = store || diary_store
                return { success: false, error: 'diary store not available' } unless s.db_ready?

                entries = s.search(query: query, limit: limit)
                log.debug("[diary] search found=#{entries.size}")
                { success: true, entries: entries, count: entries.size }
              end

              def diary_stats(store: nil, **)
                s = store || diary_store
                { success: true, agent_id: s.agent_id, entry_count: s.count, available: s.db_ready? }
              end

              private

              def diary_store
                @diary_store || Legion::Extensions::Agentic::Memory::Diary::Helpers::DiaryStore.new
              end
            end
          end
        end
      end
    end
  end
end
