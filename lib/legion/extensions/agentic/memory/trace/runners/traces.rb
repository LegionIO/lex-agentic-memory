# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/scoped_access'
require 'legion/extensions/agentic/memory/trace/helpers/trace_receipt'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Runners
            module Traces
              extend self
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::ScopedAccess

              def store_trace(type:, content_payload:, store: nil, agent_id: nil, identity: nil, domain_tags: [], receipt_id: nil, **attributes)
                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_tags?(tags: domain_tags)
                  log.warn('[memory] operation=store_trace status=rejected reason=invalid_tags')
                  return { success: false, stored: false, reason: :invalid_tags }
                end

                unless receipt_id.nil?
                  receipt = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceReceipt.new(
                    receipt_id: receipt_id, agent_id: agent_id, identity: identity, content_payload: content_payload, domain_tags: domain_tags,
                    occurred_at: attributes.delete(:occurred_at)
                  )
                  origin = attributes.fetch(:origin, :direct_experience)
                  unless receipt.valid?(type: type, origin: origin)
                    log.warn('[memory] operation=store_trace status=rejected reason=invalid_receipt')
                    return { success: false, stored: false, reason: :invalid_receipt }
                  end

                  attributes[:origin] = :direct_experience
                end

                selection = { trace_ids: receipt ? [receipt.trace_id] : [] }
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, tags: domain_tags, selection: selection,
                                          write: true, failure: { stored: false }) do |backend|
                  if identity && !Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.private_tags?(tags: domain_tags)
                    next { success: false, stored: false, reason: :owner_tag_required }
                  end

                  attributes.merge!(type: type.to_sym, content_payload: content_payload, domain_tags: domain_tags)
                  write_record(backend: backend, identity: identity, agent_id: agent_id, receipt: receipt, attributes: attributes)
                end
                log.debug do
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  "[memory] operation=store_trace scope=#{identity ? :owner : :public} stored=#{result.key?(:trace_id)} " \
                    "receipt=#{!receipt.nil?} replayed=#{result[:replayed] == true} durable=#{result.fetch(:durable, :unknown)} " \
                    "reason=#{result[:reason] || :none} elapsed_ms=#{elapsed}"
                end
                result
              end

              def trace(trace_id:, store: nil, agent_id: nil, identity: nil, **)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store,
                                          selection: { trace_ids: [trace_id] }, failure: { found: false }) do |backend|
                  trace = backend.trace(trace_id: trace_id)
                  next { found: false } unless visible_trace?(store: backend, trace: trace)

                  { found: true, trace: trace }
                end
                log.debug { "[memory] operation=trace scope=#{identity ? :owner : :public} found=#{result[:found]} reason=#{result[:reason] || :none}" }
                result
              end

              alias get_trace trace

              def retrieve_by_type(type:, store: nil,
                                   min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                   limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:type_limit],
                                   agent_id: nil, identity: nil, **)
                selection = { type: type, min_strength: min_strength, limit: limit }
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, selection: selection) do |backend|
                  traces = backend.traces_by_type(type: type.to_sym, min_strength: min_strength, limit: limit)
                  visible_results(store: backend, traces: traces)
                end
                log.debug do
                  "[memory] operation=retrieve_by_type scope=#{identity ? :owner : :public} " \
                    "returned=#{result[:count]} reason=#{result[:reason] || :none}"
                end
                result
              end

              def retrieve_by_domain(domain_tag:, store: nil,
                                     min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                     limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:domain_limit],
                                     agent_id: nil, identity: nil, contact: nil, **)
                limit = Legion::Extensions::Agentic::Memory.settings[:trace_query][:domain_limit] if limit.nil? && identity.nil?
                selection = { domain_tag: domain_tag, min_strength: min_strength, limit: limit }
                unless contact.nil?
                  receipt = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceReceipt
                  unless receipt.valid_contact?(contact: contact, identity: identity, domain_tag: domain_tag)
                    return { success: false, reason: :invalid_contact, count: 0, traces: [] }
                  end

                  selection[:contact] = contact
                end
                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, tags: [domain_tag], selection: selection) do |backend|
                  traces = backend.traces_by_domain(**selection)
                  visible_results(store: backend, traces: traces)
                end
                log.debug do
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  "[memory] operation=retrieve_by_domain scope=#{identity ? :owner : :public} returned=#{result[:count]} " \
                    "limited=#{!limit.nil?} reason=#{result[:reason] || :none} elapsed_ms=#{elapsed}"
                end
                result
              end

              def retrieve_associated(trace_id:, store: nil,
                                      min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                      limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:association_limit],
                                      agent_id: nil, identity: nil, **)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store) do |backend|
                  next { count: 0, traces: [] } unless visible_trace?(store: backend, trace: backend.trace(trace_id: trace_id))

                  traces = backend.associated_traces(trace_id: trace_id, min_strength: min_strength, limit: limit)
                  visible_results(store: backend, traces: traces)
                end
                log.debug { "[memory] operation=retrieve_associated returned=#{result[:count]} reason=#{result[:reason] || :none}" }
                result
              end

              def walk_associations(start_id:, max_hops: nil, min_strength: nil, agent_id: nil, identity: nil, store: nil, **)
                query = Legion::Extensions::Agentic::Memory.settings[:trace_query]
                Legion::Extensions::Agentic::Memory::Validation.trace_query!(trace_query: query)
                max_hops = query[:max_hops] if max_hops.nil?
                min_strength = query[:min_strength] if min_strength.nil?
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store) do |backend|
                  paths = backend.walk_associations(start_id: start_id, max_hops: max_hops, min_strength: min_strength)
                  paths.select! do |path|
                    path[:path].all? { |id| visible_trace?(store: backend, trace: backend.trace(trace_id: id)) }
                  end
                  { count: paths.size, traces: paths }
                end
                log.debug { "[memory] operation=walk_associations paths=#{result[:count]} reason=#{result[:reason] || :none}" }
                result
              end

              def retrieve_ranked(trace_ids: [], store: nil, query_time: nil, agent_id: nil, identity: nil, domain_tag: nil, **)
                selection = { trace_ids: trace_ids, domain_tag: domain_tag }
                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, tags: [domain_tag], selection: selection) do |backend|
                  traces = trace_candidates(store: backend, trace_ids: trace_ids, domain_tag: domain_tag)
                  associated = traces.flat_map { |trace| trace[:associated_traces] }.to_set
                  policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                  Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                  query_time ||= Time.now.utc
                  scored = traces.map do |trace|
                    score = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.compute_retrieval_score(
                      trace: trace, query_time: query_time, associated: associated.include?(trace[:trace_id])
                    )
                    { trace: trace, score: score }
                  end
                  { success: true, traces: scored.sort_by { |entry| -entry[:score] } }
                end
                log.debug do
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  "[memory] operation=retrieve_ranked scope=#{identity ? :owner : :public} explicit_ids=#{!trace_ids.nil?} " \
                    "ranked=#{result[:traces].size} reason=#{result[:reason] || :none} elapsed_ms=#{elapsed}"
                end
                result
              end

              def delete_trace(trace_id:, store: nil, agent_id: nil, identity: nil, **)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, selection: { trace_ids: [trace_id] },
                                          write: true, failure: { deleted: false }) do |backend|
                  next { deleted: false, reason: :not_found } unless visible_trace?(store: backend, trace: backend.trace(trace_id: trace_id))

                  next { success: false, deleted: false, reason: :persistence_failed } unless backend.delete_trace(trace_id: trace_id) == 1

                  flush_public_store(store: backend, identity: identity, agent_id: agent_id)
                  { deleted: true, trace_id: trace_id }
                end
                log.debug { "[memory] operation=delete_trace deleted=#{result[:deleted]} reason=#{result[:reason] || :none}" }
                result
              end

              def erase_partner!(identity:, agent_id: nil, store: nil, **)
                if identity.nil?
                  log.warn('[memory] operation=erase_partner status=rejected reason=identity_required')
                  return { success: false, erased: false, count: 0, reason: :identity_required }
                end

                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true,
                                          selection: { trace_ids: [] }, failure: { erased: false, durable: false, count: 0 }) do |backend|
                  { erased: true, durable: true, identity: identity, count: backend.delete_owned_traces }
                end
                log.info do
                  "[memory] operation=erase_partner erased=#{result[:erased]} durable=#{result[:durable]} " \
                    "count=#{result[:count]} reason=#{result[:reason] || :none}"
                end
                result
              end

              def retrieve_and_reinforce(limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:reinforcement_limit], store: nil, agent_id: nil,
                                         identity: nil, domain_tag: nil, trace_ids: nil, **)
                query = Legion::Extensions::Agentic::Memory.settings[:trace_query]
                Legion::Extensions::Agentic::Memory::Validation.trace_query!(trace_query: query)
                min_strength = query[:min_strength]
                selection = { trace_ids: trace_ids, domain_tag: domain_tag, min_strength: min_strength }
                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, tags: [domain_tag], selection: selection,
                                          write: true) do |backend|
                  traces = trace_candidates(store: backend, trace_ids: trace_ids, domain_tag: domain_tag, min_strength: min_strength)
                  top = traces.select { |trace| trace[:strength] >= min_strength }.sort_by { |trace| -trace[:strength] }.first(limit)
                  top.map! do |trace|
                    next trace if trace[:base_decay_rate].zero?

                    edited = trace.merge(reinforcement_count: trace[:reinforcement_count] + 1, last_reinforced: Time.now.utc)
                    unless backend.write_trace(trace: edited) == trace[:trace_id]
                      raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'reinforcement not acknowledged'
                    end

                    next edited unless local_view?(store: backend)

                    latest = backend.trace(trace_id: trace[:trace_id])
                    unless latest
                      raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                            'trace removed during reinforcement'
                    end

                    latest
                  end
                  flush_public_store(store: backend, identity: identity, agent_id: agent_id) unless top.empty?
                  { count: top.size, traces: top }
                end
                log.debug do
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  "[memory] operation=retrieve_and_reinforce scope=#{identity ? :owner : :public} returned=#{result[:count]} " \
                    "reason=#{result[:reason] || :none} elapsed_ms=#{elapsed}"
                end
                result
              end

              private

              def write_record(backend:, identity:, agent_id:, receipt:, attributes:)
                partition_id = attributes[:partition_id]
                if identity || agent_id
                  return { success: false, stored: false, reason: :scope_mismatch } if partition_id && partition_id.to_s != backend.partition_id

                  partition_id = backend.partition_id
                end

                if local_view?(store: backend) || backend.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore) ||
                   backend.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore)
                  partition_id ||= backend.partition_id
                end
                existing = backend.trace(trace_id: receipt.trace_id) if receipt
                return { **receipt.replay(trace: existing) } if existing

                trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(**attributes, partition_id: partition_id)
                receipt&.apply!(trace: trace)
                return { success: false, stored: false, reason: :persistence_failed } unless backend.write_trace(trace: trace) == trace[:trace_id]

                flush_public_store(store: backend, identity: identity, agent_id: agent_id)
                result = trace.slice(:trace_id, :trace_type, :strength)
                result[:replayed] = false if receipt
                identity ? result.merge(stored: true, durable: true) : result
              end

              def trace_candidates(store:, trace_ids:, domain_tag:, min_strength: nil)
                traces = if trace_ids
                           trace_ids.uniq.filter_map { |id| store.trace(trace_id: id) }
                         else
                           min_strength = Legion::Extensions::Agentic::Memory.settings[:trace_query][:min_strength] if min_strength.nil?
                           store.all_traces(min_strength: min_strength)
                         end
                traces.select do |trace|
                  visible_trace?(store: store, trace: trace) && (!domain_tag || Array(trace[:domain_tags]).include?(domain_tag))
                end
              end

              def visible_results(store:, traces:)
                visible = traces.select { |trace| visible_trace?(store: store, trace: trace) }
                { count: visible.size, traces: visible }
              end
            end
          end
        end
      end
    end
  end
end
