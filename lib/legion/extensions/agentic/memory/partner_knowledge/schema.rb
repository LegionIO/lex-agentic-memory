# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'date'
require 'legion/extensions/agentic/memory/trace/helpers/trace_scope'

module Legion
  module Extensions
    module Agentic
      module Memory
        class PartnerKnowledge
          # A scope is supplied by the trusted caller. It binds one agent, one
          # verified person and one context. No profile is kept by this class.
          SCHEMA = 1
          SUPPORTED_SCHEMAS = [1, 2].freeze
          MAX_ENTRIES = 48
          MAX_EVIDENCE = 6
          MAX_EPISODES = 24
          MAX_SEEN = 128
          MAX_CONCEPTS = 8
          MAX_CUES = 6
          MAX_CUE_BYTES = 64
          MAX_TOPIC_BYTES = 120
          MAX_VALUE_BYTES = 320
          # Snapshot ceiling for the four literal criteria Language can review.
          MAX_CRITERIA = 4
          # Snapshot v1 encodes a reviewed approach only for explicit evidence.
          # Tightening the live promotion policy cannot invalidate that record.
          DIRECT_EVIDENCE_FLOOR = 0.8
          KINDS = %w[preference interest need opportunity].freeze
          SCOPES = %w[standing project].freeze
          SOURCES = %w[explicit inferred].freeze
          APPROACHES = %w[checklist draft comparison diagnostic_questions].freeze
          ENTRY_FIELDS = %i[id kind scope topic value cues first last evidence].freeze
          WORK_REQUIREMENTS = %i[evidence_requirement review_requirement deliverable_requirement].freeze

          module Schema
            private

            def digest?(value)
              value.is_a?(String) && value.bytesize == 64 && value.ascii_only? && value.match?(/\A[0-9a-f]{64}\z/)
            end

            def digest(parts)
              Digest::SHA256.hexdigest(Legion::JSON.dump(parts))
            end

            def canonical(text)
              text.encode(Encoding::UTF_8).unicode_normalize(:nfkc).downcase(:fold).gsub(/[[:space:]]+/, ' ').strip
            end

            def label?(text, limit)
              return false unless text.is_a?(String) && text.bytesize.between?(1, limit) && text.valid_encoding?
              return false unless text.encoding == Encoding::UTF_8 || text.ascii_only?

              value = canonical(text)
              return false if value.empty? || text.match?(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)
              return false if value.match?(/["“”„«»「」『』\x60<>{}]|\A['‘].*['’]\z/)
              return false if value.match?(%r{://|www\.|[^\s]+@[^\s]+|-----begin |(?:secret|password|api[_ -]?key|token)\s*[:=]})
              return false if value.match?(/\b(?:system|developer|assistant|tool)\s*:|\bbearer\s+\S+|\b(?:sk|ghp|ghs|github_pat)[-_]\w{8,}/)

              value.match?(/[\p{L}\p{N}]/)
            end

            def cues?(values)
              values.is_a?(Array) && values.size <= Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CUES &&
                values.all? { |cue| label?(cue, Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CUE_BYTES) }
            end

            def confidence?(value)
              (value.is_a?(Float) || value.is_a?(Integer)) && value.finite? && value.between?(0, 1)
            end

            def fields?(row, fields)
              row.is_a?(Hash) && row.size == fields.size && fields.all? { |field| row.key?(field) }
            end

            def bounded?(list, max, &)
              list.is_a?(Array) && list.size <= max && list.all?(&)
            end

            def digests?(list, max)
              bounded?(list, max) { |id| digest?(id) } && list.uniq == list
            end

            def valid_snapshot?(state, scope)
              return false unless digest?(scope)
              return true if state.nil?
              return false unless fields?(state, %i[schema scope entries episodes seen vetoes])
              return false unless supported_schema?(state[:schema]) && state[:scope] == scope
              return false unless digests?(state[:seen], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_SEEN)

              max_entries = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_ENTRIES
              return false unless digests?(state[:vetoes], max_entries)
              return false unless bounded?(state[:entries], max_entries) { |row| valid_entry?(row, scope, schema: state[:schema]) }

              ids = state[:entries].map { |row| row[:id] }
              return false unless ids.uniq == ids
              return false unless state[:entries].uniq { |row| [topic_key(row), canonical(row[:value])] }.size == ids.size

              max_episodes = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_EPISODES
              return false unless bounded?(state[:episodes], max_episodes) { |event| valid_episode?(event, ids) }

              digests?(state[:episodes].map { |event| event[:id] }, max_episodes)
            end

            def supported_schema?(value)
              value.is_a?(Integer) && Legion::Extensions::Agentic::Memory::PartnerKnowledge::SUPPORTED_SCHEMAS.include?(value)
            end

            def valid_episode?(episode, ids)
              fields?(episode, %i[id conversation fact_ids]) && digest?(episode[:id]) && digest?(episode[:conversation]) &&
                digests?(episode[:fact_ids], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CONCEPTS) &&
                !episode[:fact_ids].empty? && (episode[:fact_ids] - ids).empty?
            end

            def entry_fields?(row)
              return false unless row.is_a?(Hash)

              requirements = requirements_for(row)
              unless requirements.empty?
                return fields?(row, Legion::Extensions::Agentic::Memory::PartnerKnowledge::ENTRY_FIELDS + requirements.keys) &&
                       work_requirements?(row)
              end
              return fields?(row, Legion::Extensions::Agentic::Memory::PartnerKnowledge::ENTRY_FIELDS) unless row.key?(:approach)

              row[:kind] == 'preference' && Legion::Extensions::Agentic::Memory::PartnerKnowledge::APPROACHES.include?(row[:approach]) &&
                fields?(row, Legion::Extensions::Agentic::Memory::PartnerKnowledge::ENTRY_FIELDS + [:approach])
            end

            def requirements_for(row)
              row.slice(*Legion::Extensions::Agentic::Memory::PartnerKnowledge::WORK_REQUIREMENTS)
            end

            # The caller has verified the wording. Keep the requested work,
            # claim and labels without granting access or retaining a transcript.
            def work_requirements?(row)
              return false unless %w[need opportunity].include?(row[:kind])
              return false if row.key?(:deliverable_requirement) && !deliverable_requirement?(row)
              return false if row.key?(:review_requirement) && !review_requirement?(row[:review_requirement])
              return true unless row.key?(:evidence_requirement)

              item = row[:evidence_requirement]
              return false unless evidence_fields?(row, item)
              return false unless source_name?(item[:source], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_TOPIC_BYTES)

              labels = item[:references]
              limit = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CUE_BYTES
              return false unless bounded?(labels, Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CUES) { |label| source_name?(label, limit) }

              labels.map { |label| canonical(label) }.uniq.size == labels.size
            end

            def evidence_fields?(row, item)
              return false unless item.is_a?(Hash)
              return fields?(item, %i[source references scope]) && %w[item work].include?(item[:scope]) unless item.key?(:display)

              fields?(item, %i[source references scope display]) && item.values_at(:scope, :display) == %w[item verbatim] &&
                row.dig(:deliverable_requirement, :format) == 'checklist'
            end

            def deliverable_requirement?(row)
              item = row[:deliverable_requirement]
              return false unless row[:kind] == 'need' && fields?(item, %i[format criteria])
              return false unless Legion::Extensions::Agentic::Memory::PartnerKnowledge::APPROACHES.include?(item[:format])

              criteria = item[:criteria]
              limit = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_VALUE_BYTES
              count = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CRITERIA
              return false unless bounded?(criteria, count) { |text| label?(text, limit) && text == text.strip }

              criteria.uniq { |text| canonical(text) }.size == criteria.size
            end

            def review_requirement?(item)
              return false unless fields?(item, %i[kind claim]) && item[:kind] == 'independent_challenge'

              text = item[:claim]
              label?(text, Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_VALUE_BYTES) && text == text.strip
            end

            def source_name?(label, limit)
              label?(label, limit) && label == label.strip && !canonical(label).match?(%r{[/\\:;?!#]|(?:\A\.|\.\.)})
            end

            def valid_entry?(row, scope, schema:)
              return false unless entry_fields?(row)
              return false unless Legion::Extensions::Agentic::Memory::PartnerKnowledge::KINDS.include?(row[:kind])
              return false unless Legion::Extensions::Agentic::Memory::PartnerKnowledge::SCOPES.include?(row[:scope])
              return false unless label?(row[:topic], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_TOPIC_BYTES)
              return false unless label?(row[:value], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_VALUE_BYTES) && cues?(row[:cues])
              return false unless digest?(row[:first]) && digest?(row[:last]) && row[:id] == fact_id(row, scope)

              supported_entry?(row, schema: schema)
            end

            def supported_entry?(row, schema:)
              max_evidence = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_EVIDENCE
              return false unless bounded?(row[:evidence], max_evidence) { |evidence| valid_evidence?(evidence, schema: schema) }
              return false if (row.key?(:approach) || requirements_for(row).any?) && !explicit?(row)

              !row[:evidence].empty? &&
                digests?(row[:evidence].map { |item| item[:id] }, max_evidence) &&
                digests?(row[:evidence].map { |item| item[:conversation] }, max_evidence)
            end

            def valid_evidence?(evidence, schema:)
              fields = %i[id conversation source confidence]
              fields += %i[basis occurred_at speaker] if schema == 2
              fields?(evidence, fields) && (schema == 1 || provenance?(evidence)) &&
                digest?(evidence[:id]) && digest?(evidence[:conversation]) &&
                Legion::Extensions::Agentic::Memory::PartnerKnowledge::SOURCES.include?(evidence[:source]) && confidence?(evidence[:confidence])
            end

            def provenance?(evidence)
              basis = evidence[:basis]
              bounded?(basis, Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_EVIDENCE) do |tuple|
                tuple.is_a?(Array) && tuple.size == 3 && tuple.zip([64, 320, 320]).all? { |part, limit| source_reference?(part, limit) }
              end && basis.uniq == basis && occurrence_time?(evidence[:occurred_at]) &&
                (evidence[:speaker].nil? || Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: evidence[:speaker]))
            end

            def source_reference?(value, limit)
              value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
                value.bytesize.between?(1, limit) && !value.match?(/\A[[:space:]]*\z/) && !value.match?(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)
            end

            def occurrence_time?(value)
              return true if value.nil?
              return false unless value.is_a?(String) && value.valid_encoding? && value.ascii_only? &&
                                  value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\z/)

              Date.valid_date?(value[0, 4].to_i, value[5, 2].to_i, value[8, 2].to_i) &&
                value[11, 2].to_i < 24 && value[14, 2].to_i < 60 && value[17, 2].to_i < 60
            end

            def topic_key(row)
              [row[:kind], row[:scope], canonical(row[:topic])]
            end

            def fact_id(row, scope)
              fields = [scope, *topic_key(row), canonical(row[:value]), row[:first]]
              fields << row[:approach] if row.key?(:approach)
              if row.key?(:evidence_requirement)
                item = row[:evidence_requirement]
                fields << item.values_at(:source, :references, :scope)
                fields << item[:display] if item.key?(:display)
              end
              fields << row[:review_requirement].values_at(:kind, :claim) if row.key?(:review_requirement)
              fields << row[:deliverable_requirement].values_at(:format, :criteria) if row.key?(:deliverable_requirement)
              digest(fields)
            end

            def direct?(row)
              row[:source] == 'explicit' && row[:confidence] >= Legion::Extensions::Agentic::Memory::PartnerKnowledge::DIRECT_EVIDENCE_FLOOR
            end

            def explicit?(row)
              row[:evidence].any? { |item| direct?(item) }
            end

            def copy(value)
              case value
              when Hash then value.transform_values { |item| copy(item) }
              when Array then value.map { |item| copy(item) }
              when String then value.dup
              else value
              end
            end
          end
        end
      end
    end
  end
end
