# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Palimpsest
          module Runners
            module CognitivePalimpsest
              include Legion::Logging::Helper

              include Helpers::Constants
              include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)

              def create_palimpsest(topic:, domain: :unknown, engine: nil, **)
                p = resolve_engine(engine).create(topic: topic, domain: domain)
                log.debug { "[memory] operation=create_palimpsest status=#{p ? :created : :limit_or_duplicate}" }
                return { success: false, reason: :limit_or_duplicate } unless p

                { success: true, id: p.id, topic: p.topic, domain: p.domain }
              end

              def overwrite_belief(topic:, content:, confidence: DEFAULT_CONFIDENCE,
                                   author: :system, engine: nil, **)
                layer = resolve_engine(engine).overwrite(
                  topic:      topic,
                  content:    content,
                  confidence: confidence,
                  author:     author
                )
                log.debug { "[memory] operation=overwrite_belief status=#{layer ? :written : :limit_reached} version=#{layer&.version}" }
                return { success: false, reason: :limit_reached } unless layer

                { success: true, layer_id: layer.id, version: layer.version,
                  confidence: layer.confidence.round(4) }
              end

              def peek_through_belief(topic:, depth: 1, engine: nil, **)
                layers = resolve_engine(engine).peek_through(topic: topic, depth: depth)
                log.debug { "[memory] operation=peek_through_belief depth=#{depth} returned=#{layers.size}" }
                { success: true, layers: layers, count: layers.size }
              end

              def erode_belief(topic:, rate: EROSION_RATE, engine: nil, **)
                result = resolve_engine(engine).erode(topic: topic, rate: rate)
                log.debug { "[memory] operation=erode_belief found=#{!result.nil?} confidence=#{result&.round(4)}" }
                return { success: false, reason: :not_found } if result.nil?

                { success: true, topic: topic, confidence: result.round(4) }
              end

              def ghost_layers(topic:, engine: nil, **)
                layers = resolve_engine(engine).ghost_layers_for(topic: topic)
                log.debug { "[memory] operation=ghost_layers returned=#{layers.size}" }
                { success: true, layers: layers, count: layers.size }
              end

              def all_ghost_layers(engine: nil, **)
                layers = resolve_engine(engine).all_ghost_layers
                log.debug { "[memory] operation=all_ghost_layers returned=#{layers.size}" }
                { success: true, layers: layers, count: layers.size }
              end

              def domain_archaeology(domain:, engine: nil, **)
                layers = resolve_engine(engine).domain_archaeology(domain: domain)
                log.debug { "[memory] operation=domain_archaeology returned=#{layers.size}" }
                { success: true, layers: layers, count: layers.size }
              end

              def belief_drift(topic:, engine: nil, **)
                result = resolve_engine(engine).belief_drift(topic: topic)
                log.debug { "[memory] operation=belief_drift found=#{!result.nil?} drift=#{result&.fetch(:drift)}" }
                return { success: false, reason: :not_found } unless result

                { success: true }.merge(result)
              end

              def overwrite_frequency(topic:, engine: nil, **)
                count = resolve_engine(engine).overwrite_frequency(topic: topic)
                log.debug { "[memory] operation=overwrite_frequency found=#{!count.nil?} overwrites=#{count}" }
                return { success: false, reason: :not_found } if count.nil?

                { success: true, topic: topic, overwrite_count: count }
              end

              def most_rewritten(limit: 10, engine: nil, **)
                palimpsests = resolve_engine(engine).most_rewritten(limit: limit)
                log.debug { "[memory] operation=most_rewritten limit=#{limit} returned=#{palimpsests.size}" }
                { success: true, palimpsests: palimpsests, count: palimpsests.size }
              end

              def decay_all_ghosts(ghost_rate: GHOST_DECAY, engine: nil, **)
                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                resolve_engine(engine).decay_all!(ghost_rate: ghost_rate)
                log.debug do
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  "[memory] operation=decay_all_ghosts status=complete elapsed_ms=#{elapsed}"
                end
                { success: true }
              end

              def palimpsest_report(engine: nil, **)
                report = resolve_engine(engine).palimpsest_report
                log.debug do
                  "[memory] operation=palimpsest_report topics=#{report[:palimpsest_count]} " \
                    "ghosts=#{report[:total_ghosts]} average_drift=#{report[:average_drift]}"
                end
                { success: true }.merge(report)
              end

              private

              def resolve_engine(engine)
                engine || default_engine
              end

              def default_engine
                @default_engine ||= Helpers::PalimpsestEngine.new
              end
            end
          end
        end
      end
    end
  end
end
