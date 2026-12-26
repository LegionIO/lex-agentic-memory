# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Archaeology
          module Runners
            module CognitiveArchaeology
              include Legion::Logging::Helper

              extend self

              def create_site(domain:, engine: nil, **)
                eng  = resolve_engine(engine)
                site = eng.create_site(domain: domain)
                log.debug { "[memory] operation=create_site depth=#{site.current_depth} artifacts=#{site.artifacts_found.size}" }
                { success: true, site: site.survey }
              rescue ArgumentError => e
                handle_exception(e, level: :warn, operation: __method__)
                { success: false, error: e.message }
              end

              def dig(site_id:, engine: nil, **)
                eng    = resolve_engine(engine)
                result = eng.dig(site_id: site_id)
                log.debug { "[memory] operation=dig advanced=#{result[:dug]} depth=#{result.dig(:site, :current_depth)}" }
                { success: true }.merge(result)
              rescue ArgumentError => e
                handle_exception(e, level: :warn, operation: __method__)
                { success: false, error: e.message }
              end

              def excavate(site_id:, engine: nil, **)
                eng      = resolve_engine(engine)
                artifact = eng.excavate(site_id: site_id)
                log.debug { "[memory] operation=excavate depth=#{artifact.depth_level} preservation=#{artifact.preservation_quality}" }
                { success: true, artifact: artifact.to_h }
              rescue ArgumentError => e
                handle_exception(e, level: :warn, operation: __method__)
                { success: false, error: e.message }
              end

              def restore_artifact(artifact_id:, boost: 0.15, engine: nil, **)
                eng      = resolve_engine(engine)
                artifact = eng.restore_artifact(
                  artifact_id: artifact_id, boost: boost
                )
                log.debug { "[memory] operation=restore_artifact preservation=#{artifact.preservation_quality} integrity=#{artifact.integrity}" }
                { success: true, artifact: artifact.to_h }
              rescue ArgumentError => e
                handle_exception(e, level: :warn, operation: __method__)
                { success: false, error: e.message }
              end

              def list_artifacts(engine: nil, type: nil, domain: nil,
                                 depth_level: nil, **)
                eng     = resolve_engine(engine)
                results = filter_results(eng.all_artifacts,
                                         type: type, domain: domain,
                                         depth_level: depth_level)
                log.debug { "[memory] operation=list_artifacts returned=#{results.size} filtered=#{!(type || domain || depth_level).nil?}" }
                { success: true, artifacts: results.map(&:to_h),
                  count: results.size }
              end

              def decay_all(rate: Helpers::Constants::PRESERVATION_DECAY, engine: nil, **)
                eng = resolve_engine(engine)
                eng.decay_all!(rate: rate)
                remaining = eng.all_artifacts.size
                log.debug { "[memory] operation=archaeology_decay retained=#{remaining}" }
                { success: true, remaining: remaining }
              end

              def archaeology_status(engine: nil, **)
                eng = resolve_engine(engine)
                report = eng.archaeology_report
                log.debug { "[memory] operation=archaeology_status sites=#{report[:total_sites]} artifacts=#{report[:total_artifacts]}" }
                { success: true, report: report }
              end

              include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)

              private

              def filter_results(artifacts, type:, domain:, depth_level:)
                r = artifacts
                r = r.select { |a| a.artifact_type == type.to_sym } if type
                r = r.select { |a| a.domain == domain.to_sym } if domain
                r = r.select { |a| a.depth_level == depth_level.to_sym } if depth_level
                r
              end

              def resolve_engine(engine)
                engine || default_engine
              end

              def default_engine
                @default_engine ||= Helpers::ArchaeologyEngine.new
              end
            end
          end
        end
      end
    end
  end
end
