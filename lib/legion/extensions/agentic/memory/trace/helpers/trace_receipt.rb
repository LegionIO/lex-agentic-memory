# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/agentic/memory/trace/helpers/trace_scope'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # The host authenticates the owner and authorizes each attempt.
            # Only an accepted interaction or correction has a stable receipt.
            class TraceReceipt
              def self.digest?(value:, **)
                value.is_a?(String) && value.ascii_only? && value.match?(/\A[0-9a-f]{64}\z/)
              end

              def self.accepted_input?(payload:, **)
                ids = payload.values_at(:conversation_id, :exchange_id)
                unless ids.all? { |id| id.is_a?(String) && Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: id) }
                  return false
                end

                payload[:event_id] == Digest::SHA256.hexdigest(Legion::JSON.dump(['input', *ids]))
              end

              def self.valid_contact?(contact:, identity:, domain_tag:, **)
                return false unless identity.is_a?(String) && domain_tag == "partner:#{identity}" && contact.is_a?(Hash)
                return false unless contact[:context_key] == 'global' || digest?(value: contact[:context_key])
                return false unless digest?(value: contact[:generation])

                events = contact[:events]
                limit = Legion::Extensions::Agentic::Memory.settings[:trace_query][:contact_sample_limit]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: limit, name: 'trace_query.contact_sample_limit', range: 1..400)
                events.is_a?(Array) && events.size <= limit && events.all? { |id| digest?(value: id) }
              end

              def self.matches_contact?(trace:, identity:, contact:, **)
                return false unless trace[:trace_type] == :episodic && trace[:origin] == :direct_experience && trace[:storage_tier] != :erased

                tags = trace[:domain_tags]
                return false unless tags.include?('partner_interaction') && tags.include?("partner:#{identity}")

                data = trace[:content_payload]
                data.is_a?(Hash) && data[:identity] == identity && data[:context_key] == contact[:context_key] &&
                  data[:generation] == contact[:generation] && contact[:events].include?(data[:event_id]) && accepted_input?(payload: data)
              end

              def self.trace_id_for(kind:, scope:, payload:, event_id:, **)
                key = [kind, scope.agent_id, scope.identity, payload[:context_key], payload[:generation], event_id]
                Digest::SHA256.hexdigest(Legion::JSON.dump(key))
              end

              def initialize(receipt_id:, agent_id:, identity:, content_payload:, domain_tags:, occurred_at:, **)
                @owner = identity
                @agent = agent_id
                @scope = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(agent_id: agent_id, identity: identity)
                @receipt = receipt_id
                @payload = content_payload
                @tags = domain_tags
                @occurred_at = occurred_at
              end

              def valid?(type:, origin:, **)
                return false unless type.to_s == 'episodic' && origin.to_s == 'direct_experience'
                return false unless @agent.is_a?(String) && @owner.is_a?(String) && @payload.is_a?(Hash)
                return false unless @scope.valid?
                return false unless @payload[:identity] == @owner && self.class.digest?(value: @receipt)
                return false unless self.class.digest?(value: @payload[:generation])
                return false unless @payload[:context_key] == 'global' || self.class.digest?(value: @payload[:context_key])

                valid_source?
              end

              def trace_id(**)
                self.class.trace_id_for(kind: @tags.first, scope: @scope, payload: @payload, event_id: @receipt)
              end

              def apply!(trace:, **)
                trace[:trace_id] = trace_id
                return unless @occurred_at

                trace[:created_at] = trace[:last_reinforced] = trace[:last_decayed] = Time.at(@occurred_at).utc
              end

              def replay(trace:, **)
                accepted = trace[:trace_type] == :episodic && trace[:origin] == :direct_experience &&
                           trace[:storage_tier] != :erased && trace[:domain_tags] == @tags &&
                           (!@occurred_at || trace[:created_at].to_i == @occurred_at) &&
                           stable_content(trace[:content_payload]) == stable_content(Legion::JSON.load(Legion::JSON.dump(@payload)))
                return { success: false, stored: false, reason: :receipt_conflict } unless accepted

                trace.slice(:trace_id, :trace_type, :strength).merge(stored: true, durable: true, replayed: true)
              end

              private

              def valid_source?
                owner_tag = "partner:#{@owner}"
                case @tags
                when ['correction', owner_tag]
                  @occurred_at.nil? && @payload.values_at(:feedback_id, :advisory_id).all? { |id| id.is_a?(String) && !id.strip.empty? }
                when ['partner_interaction', @payload[:channel].to_s, owner_tag]
                  return false unless @occurred_at.nil? || (@occurred_at.is_a?(Integer) && @occurred_at.between?(1, Time.now.to_i))
                  return false unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: @payload[:channel])

                  @payload[:event_id] == @receipt && self.class.accepted_input?(payload: @payload)
                else
                  false
                end
              end

              # A retry after restart may no longer have the transient affect
              # and bond observations. Never rewrite either on the first row.
              def stable_content(payload)
                return payload unless @tags.first == 'partner_interaction' && payload.is_a?(Hash)

                payload.except(:bond_role, :emotional_context)
              end
            end
          end
        end
      end
    end
  end
end
