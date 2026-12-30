# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'
require 'legion/logging'
require 'legion/json'
require 'legion/extensions/agentic/memory/trace/storage_error'
require 'securerandom'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            module Trace
              TRACE_TYPES = %i[firmware identity procedural trust semantic episodic sensory].freeze

              ORIGINS = %i[firmware direct_experience mesh_transfer imprint derived_summary].freeze

              STORAGE_TIERS = %i[hot warm cold erased].freeze

              VALENCE_SCALAR_KEYS = %i[valence emotional_valence sentiment polarity score].freeze

              extend Legion::Logging::Helper

              module_function

              def new_trace(type:, content_payload:, content_embedding: nil, emotional_valence: 0.0, # rubocop:disable Metrics/ParameterLists
                            emotional_intensity: 0.0, domain_tags: [], origin: :direct_experience,
                            source_agent_id: nil, partition_id: nil, imprint_active: false,
                            unresolved: false, consolidation_candidate: false, confidence: nil, **)
                raise ArgumentError, "invalid trace type: #{type}" unless TRACE_TYPES.include?(type)
                raise ArgumentError, "invalid origin: #{origin}" unless ORIGINS.include?(origin)

                # Firmware is permanent. Its strength and zero decay are invariants.
                config = Legion::Extensions::Agentic::Memory.settings[:trace]
                strength = type == :firmware ? 1.0 : config[:starting_strengths][type]
                decay_rate = type == :firmware ? 0.0 : config[:base_decay_rates][type]
                confidence = type == :firmware ? 1.0 : config[:default_confidence] if confidence.nil?
                Legion::Extensions::Agentic::Memory::Validation.number!(value: strength, name: "trace.starting_strengths.#{type}", range: 0..1)
                Legion::Extensions::Agentic::Memory::Validation.number!(value: decay_rate, name: "trace.base_decay_rates.#{type}", range: 0..)
                Legion::Extensions::Agentic::Memory::Validation.number!(value: confidence, name: 'trace.confidence', range: 0..1)

                now = Time.now.utc
                emotional_context = normalize_trace_affect(
                  emotional_valence:   emotional_valence,
                  emotional_intensity: emotional_intensity
                )

                {
                  trace_id:                SecureRandom.uuid,
                  trace_type:              type,
                  content_embedding:       content_embedding,
                  content_payload:         content_payload,
                  strength:                strength,
                  peak_strength:           strength,
                  base_decay_rate:         decay_rate,
                  emotional_valence:       emotional_context[:emotional_valence],
                  emotional_intensity:     emotional_context[:emotional_intensity],
                  domain_tags:             Array(domain_tags),
                  origin:                  origin,
                  source_agent_id:         source_agent_id,
                  created_at:              now,
                  last_reinforced:         now,
                  last_decayed:            now,
                  reinforcement_count:     imprint_active ? 1 : 0,
                  confidence:              confidence,
                  storage_tier:            :hot,
                  partition_id:            partition_id || Legion::Extensions::Agentic::Memory.settings[:agent_id].to_s.dup,
                  encryption_key_id:       nil,
                  associated_traces:       [],
                  parent_trace_id:         nil,
                  child_trace_ids:         [],
                  unresolved:              unresolved,
                  consolidation_candidate: consolidation_candidate
                }
              end

              # Both the original and the newer link names can reach a store.
              # Remove references once per batch, including legacy records.
              def detach_references!(trace:, ids:, **)
                changed = false
                %i[associated_traces child_trace_ids child_ids].each do |field|
                  links = trace[field]
                  next unless links.is_a?(Array) && links.any? { |id| ids.include?(id) }

                  trace[field] = links.reject { |id| ids.include?(id) }
                  changed = true
                end
                %i[parent_trace_id parent_id].each do |field|
                  next unless ids.include?(trace[field])

                  trace[field] = nil
                  changed = true
                end
                changed
              end

              def valid_trace?(trace)
                return false unless trace.is_a?(Hash)
                return false unless TRACE_TYPES.include?(trace[:trace_type])
                return false unless trace[:strength].is_a?(Numeric)
                return false unless trace[:strength].between?(0.0, 1.0)

                true
              end

              def normalize_trace_affect(trace)
                normalized = trace.dup
                normalized[:emotional_valence] = normalize_emotional_valence(normalized[:emotional_valence])
                normalized[:emotional_intensity] = normalize_emotional_intensity(normalized[:emotional_intensity])
                normalized
              end

              def normalize_emotional_valence(value)
                normalize_scalar(value, min: -1.0, max: 1.0, hash_keys: VALENCE_SCALAR_KEYS)
              end

              def normalize_emotional_intensity(value)
                normalize_scalar(value, min: 0.0, max: 1.0)
              end

              def normalize_scalar(value, min:, max:, hash_keys: [])
                case value
                when Numeric
                  value.to_f.clamp(min, max)
                when String
                  normalize_string_scalar(value, min: min, max: max, hash_keys: hash_keys)
                when Hash
                  normalize_hash_scalar(value, min: min, max: max, hash_keys: hash_keys)
                else
                  0.0
                end
              end

              def normalize_string_scalar(value, min:, max:, hash_keys:)
                stripped = value.strip
                return 0.0 if stripped.empty?

                number = Float(stripped, exception: false)
                return number.clamp(min, max) if number

                parsed = parse_structured_scalar(stripped)
                return normalize_scalar(parsed, min: min, max: max, hash_keys: hash_keys) if parsed

                0.0
              end

              def normalize_hash_scalar(value, min:, max:, hash_keys:)
                symbolized = symbolize_keys(value)
                scalar_value = hash_keys.lazy.map { |key| symbolized[key] }.find { |candidate| scalar_candidate?(candidate) }
                return normalize_scalar(scalar_value, min: min, max: max, hash_keys: hash_keys) if scalar_candidate?(scalar_value)

                numeric_values = symbolized.values.select { |candidate| scalar_candidate?(candidate) }
                return normalize_scalar(numeric_values.first, min: min, max: max, hash_keys: hash_keys) if numeric_values.one?

                0.0
              end

              def parse_structured_scalar(value)
                return unless value.start_with?('{', '[')

                Legion::JSON.load(value)
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_trace_scalar)
                nil
              end

              def scalar_candidate?(value)
                value.is_a?(Numeric) || value.is_a?(String)
              end

              def symbolize_keys(value)
                case value
                when Hash
                  value.each_with_object({}) do |(key, nested), memo|
                    memo[key.to_sym] = symbolize_keys(nested)
                  end
                when Array
                  value.map { |nested| symbolize_keys(nested) }
                else
                  value
                end
              end
            end
          end
        end
      end
    end
  end
end
