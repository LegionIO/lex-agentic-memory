# frozen_string_literal: true

require 'sequel'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # The caller authenticates the principal. Tags are evidence of ownership,
            # never a way to infer the reader's identity.
            class TraceScope
              attr_reader :agent_id, :identity

              def initialize(agent_id:, identity: nil, **)
                @agent_id = identifier(agent_id)
                @identity = identifier(identity) unless identity.nil?
                @owner_tags = @identity ? ["owner:#{@identity}", "partner:#{@identity}"] : []
              end

              def valid?(**)
                self.class.valid_identifier?(value: agent_id) && (identity.nil? || self.class.valid_identifier?(value: identity))
              end

              def self.valid_host_boot?(boot:, **)
                return false unless boot.is_a?(Hash) && boot[:agent_id].is_a?(String)

                token = boot[:generation]
                token.instance_of?(Object) && token.frozen? && valid_identifier?(value: boot[:agent_id])
              end

              def self.valid_identifier?(value:, **)
                return false unless value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Integer)

                text = value.to_s
                text.bytesize.between?(1, 512) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?) &&
                  !text.include?("\0") && !text.strip.empty? && !%w[default anonymous unknown].include?(text.strip.downcase)
              end

              def self.valid_tags?(tags:, **)
                return true if tags.nil?
                return false unless tags.is_a?(Array)

                tags.all? do |tag|
                  next true if tag.is_a?(Symbol)

                  tag.is_a?(String) && tag.valid_encoding? && (tag.encoding == Encoding::UTF_8 || tag.ascii_only?)
                end
              end

              def self.public_tags?(tags:, **)
                valid_tags?(tags: tags) && !private_tags?(tags: tags)
              end

              def self.public_trace?(trace:, **)
                public_tags?(tags: trace[:domain_tags]) && !operational_trace?(trace: trace)
              end

              # Earlier logging hooks emitted exactly two tags. The second
              # came from the bracketed component, or the literal fallback.
              # A user's tagged issue, correction or structured observation
              # is distinct from that legacy log envelope.
              def self.operational_trace?(trace:, **)
                return true if trace[:trace_type].to_s == 'operational_fault'
                return false unless trace[:trace_type].to_s == 'episodic' && trace[:origin].to_s == 'direct_experience'

                tags = trace[:domain_tags]
                return false unless tags.is_a?(Array) && tags.size == 2 && tags.first == 'error' && !private_tags?(tags: tags)

                message = trace[:content_payload] || trace[:content]
                return false unless message.is_a?(String) && !message.empty? && message.valid_encoding?

                # Earlier logger rows can be marked resolved while retaining the
                # exception and its backtrace. Mirror the SQLite history filter.
                return tags.last == 'unknown' && legacy_stack?(message: message) unless trace[:unresolved] == true

                tags.last == (message[/\A\[([^\]]+)\]/, 1] || 'unknown').downcase
              end

              def self.legacy_stack?(message:)
                message.match?(/\A[A-Z]\w*:/) && message.include?("\n") && message.match?(/\.rb:\d+:in /)
              end
              private_class_method :legacy_stack?

              def self.private_tags?(tags:, **)
                Array(tags).any? { |tag| tag.to_s.match?(/\A(?:partner|owner):/i) }
              end

              def permits?(tags:, **)
                return false unless self.class.valid_tags?(tags: tags)

                owners = Array(tags).map(&:to_s).grep(/\A(?:partner|owner):/i)
                return owners.empty? if identity.nil?

                !owners.empty? && (owners - @owner_tags).empty?
              end

              # Apply all ownership checks before sorting, limiting, or loading content.
              # SQLite's LIKE is case insensitive; compare exact tag values instead.
              def rows(db:, **)
                rows = Legion::Data::Model::Local::Memory::Trace.on(database: db).where(partition_id: agent_id)
                rows = rows.exclude(trace_type: 'operational_fault')
                rows = rows.where(Sequel.lit("CASE WHEN json_valid(domain_tags) THEN json_type(domain_tags) = 'array' ELSE domain_tags IS NULL END"))
                rows = rows.where(Sequel.lit("NOT EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE type != 'text')"))
                rows = rows.where(Sequel.lit('EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value IN (?, ?))', *@owner_tags)) if identity
                forbidden = "lower(substr(value, 1, 6)) = 'owner:' OR lower(substr(value, 1, 8)) = 'partner:'"
                allowed = identity ? ' AND value NOT IN (?, ?)' : ''
                rows.where(Sequel.lit("NOT EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE (#{forbidden})#{allowed})", *@owner_tags))
              end

              # Project scalar fields only. Different input pairs claiming the
              # same event must not suppress each other before digest validation.
              def contact_samples(rows:, context_key:, generation:, limit:, events: nil, **)
                raise ArgumentError, 'contact reads require a private scope' unless identity && valid?

                payload = Sequel.lit('CASE WHEN json_valid(content) THEN content END')
                event = Sequel.function(:json_extract, payload, '$.event_id')
                conversation = Sequel.function(:json_extract, payload, '$.conversation_id')
                exchange = Sequel.function(:json_extract, payload, '$.exchange_id')
                rows = rows.where(trace_type: 'episodic', origin: 'direct_experience').exclude(storage_tier: 'erased')
                           .where(Sequel.lit("EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value = 'partner_interaction')"))
                           .where(Sequel.lit('EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value = ?)', "partner:#{identity}"))
                           .where(Sequel.function(:json_extract, payload, '$.identity')    => identity,
                                  Sequel.function(:json_extract, payload, '$.context_key') => context_key,
                                  Sequel.function(:json_extract, payload, '$.generation')  => generation,
                                  Sequel.function(:length, event)                          => 64)
                rows = rows.where(event => events) unless events.nil?
                return [] if limit.zero?

                high_water = rows.max(:id)
                return [] unless high_water

                rows = rows.where(Sequel[:id] <= high_water)
                originals = rows.group(event, conversation, exchange).select(Sequel.function(:min, :id))
                candidates = rows.where(id: originals).order(Sequel.desc(:created_at), Sequel.desc(:id)).limit(limit)
                                 .select(:id, :created_at, Sequel.cast(:created_at, String).as(:position), event.as(:event_id),
                                         conversation.as(:conversation_id), exchange.as(:exchange_id))
                accepted_contact_samples(candidates: candidates, limit: limit)
              end

              private

              def accepted_contact_samples(candidates:, limit:)
                samples = {}
                cursor = nil
                while samples.size < limit
                  page = cursor ? candidates.where(Sequel.lit('(created_at, id) < (?, ?)', cursor[:position], cursor[:id])).all : candidates.all
                  page.each do |row|
                    next unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceReceipt.accepted_input?(payload: row)

                    samples[row[:event_id]] = row
                    break if samples.size == limit
                  end
                  break if page.size < limit

                  cursor = page.last
                end
                samples.values.reverse
              end

              def identifier(value)
                return '' unless value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Integer)

                value.to_s.dup.freeze
              end
            end
          end
        end
      end
    end
  end
end
