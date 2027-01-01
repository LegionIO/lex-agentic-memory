# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge/schema'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Consolidation
          module Helpers
            module Extractor
              extend Legion::Extensions::Agentic::Memory::PartnerKnowledge::Schema

              CATEGORY_PATTERNS = {
                decisions:   /\b(decided|decision|went with|choose|chosen|locked in|settled on)\b/i,
                preferences: /\b(always|never|prefer|preference|use .* by default|do not|don't)\b/i,
                milestones:  /\b(worked|fixed|green|merged|shipped|completed|breakthrough|finally)\b/i,
                problems:    /\b(bug|failed|failing|failure|broken|error|crash|root cause|regression|blocked)\b/i,
                discoveries: /\b(found|learned|discovered|turns out|confirmed|observed)\b/i
              }.freeze

              module_function

              def extract(transcript:, with_sources: false, **)
                return extract_sources(transcript) if with_sources

                lines = transcript_lines(transcript)
                CATEGORY_PATTERNS.each_with_object({}) do |(category, pattern), summary|
                  summary[category] = lines.grep(pattern).uniq
                end
              end

              def extract_sources(transcript)
                messages = case transcript
                           when String then [transcript]
                           when Array then transcript
                           else session_messages(transcript)
                           end
                entries = messages.flat_map do |message|
                  metadata = source_metadata(message)
                  transcript_lines(entry_text(message)).map { |text| copy(metadata).merge(text: text) }
                end
                CATEGORY_PATTERNS.each_with_object({}) do |(category, pattern), summary|
                  summary[category] = entries.select { |entry| pattern.match?(entry[:text]) }
                                             .uniq { |entry| [entry[:text], entry[:basis]] }
                end
              end

              def source_metadata(message)
                hash = message.respond_to?(:to_h) ? message.to_h : {}
                metadata = %i[basis occurred_at speaker role].to_h do |key|
                  [key, hash.key?(key) ? hash[key] : hash[key.to_s]]
                end
                metadata[:basis] = [] if metadata[:basis].nil?
                metadata[:speaker] = metadata[:occurred_at] = nil if metadata[:basis].is_a?(Array) && metadata[:basis].empty?
                raise ArgumentError, 'invalid compaction source lineage' unless provenance?(metadata)

                metadata.delete(:role) if metadata[:role].nil?
                metadata[:role] = metadata[:role].to_s if metadata.key?(:role)
                metadata
              end

              def transcript_lines(transcript)
                text = transcript_text(transcript)
                text.split(/[\r\n]+|(?<=[.!?])\s+/)
                    .map { |line| line.strip.gsub(/\s+/, ' ') }
                    .reject(&:empty?)
              end

              def transcript_text(transcript)
                case transcript
                when String
                  transcript
                when Array
                  transcript.map { |entry| entry_text(entry) }.join("\n")
                else
                  session_messages(transcript).map { |entry| entry_text(entry) }.join("\n")
                end
              end

              def session_messages(session)
                return [] unless session
                return session[:transcript] || session['transcript'] || session[:messages] || session['messages'] || [] if session.is_a?(Hash)
                return session.transcript if session.respond_to?(:transcript)
                return session.messages if session.respond_to?(:messages)
                return session.chat.messages if session.respond_to?(:chat) && session.chat.respond_to?(:messages)

                []
              end

              def entry_text(entry)
                return entry if entry.is_a?(String)

                if entry.respond_to?(:to_h)
                  hash = entry.to_h
                  return hash[:content] || hash['content'] || hash[:text] || hash['text'] || hash.to_s
                end

                entry.respond_to?(:content) ? entry.content.to_s : entry.to_s
              end
            end
          end
        end
      end
    end
  end
end
