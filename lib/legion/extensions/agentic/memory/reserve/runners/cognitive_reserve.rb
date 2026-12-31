# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Reserve
          module Runners
            module CognitiveReserve
              include Legion::Logging::Helper

              include Helpers::Constants
              include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)

              def add_cognitive_pathway(function:, domain: :general, capacity: DEFAULT_CAPACITY, **)
                pathway = engine.add_pathway(function: function, domain: domain, capacity: capacity)
                log.debug { "[memory] operation=add_cognitive_pathway created=#{!pathway.nil?} capacity=#{pathway&.capacity}" }
                return { success: false, reason: :limit_reached } unless pathway

                { success: true, pathway_id: pathway.id, capacity: pathway.capacity }
              end

              def link_backup_pathway(primary_id:, backup_id:, **)
                result = engine.link_backup(primary_id: primary_id, backup_id: backup_id)
                log.debug { "[memory] operation=link_backup_pathway linked=#{!result.nil?} backups=#{result&.backup_ids&.size || 0}" }
                return { success: false, reason: :not_found } unless result

                { success: true, primary_id: primary_id, backup_id: backup_id, backup_count: result.backup_ids.size }
              end

              def damage_cognitive_pathway(pathway_id:, amount:, **)
                pathway = engine.damage_pathway(pathway_id: pathway_id, amount: amount)
                log.debug { "[memory] operation=damage_cognitive_pathway state=#{pathway&.state || :not_found} capacity=#{pathway&.capacity}" }
                return { success: false, reason: :not_found } unless pathway

                {
                  success:            true,
                  pathway_id:         pathway_id,
                  capacity:           pathway.capacity.round(4),
                  state:              pathway.state,
                  effective_capacity: engine.effective_capacity(pathway_id: pathway_id)&.round(4)
                }
              end

              def recover_cognitive_pathway(pathway_id:, amount: RECOVERY_RATE, **)
                pathway = engine.recover_pathway(pathway_id: pathway_id, amount: amount)
                log.debug { "[memory] operation=recover_cognitive_pathway state=#{pathway&.state || :not_found} capacity=#{pathway&.capacity}" }
                return { success: false, reason: :not_found } unless pathway

                { success: true, pathway_id: pathway_id, capacity: pathway.capacity.round(4), state: pathway.state }
              end

              def cognitive_reserve_assessment(**)
                result = {
                  success:         true,
                  overall_reserve: engine.overall_reserve.round(4),
                  reserve_label:   engine.reserve_label,
                  most_vulnerable: engine.most_vulnerable,
                  degraded:        engine.degraded_pathways,
                  failed:          engine.failed_pathways
                }
                log.debug do
                  "[memory] operation=cognitive_reserve_assessment reserve=#{result[:overall_reserve]} " \
                    "degraded=#{result[:degraded].size} failed=#{result[:failed].size}"
                end
                result
              end

              def domain_cognitive_reserve(domain:, **)
                result = {
                  success:       true,
                  domain:        domain,
                  reserve:       engine.domain_reserve(domain: domain).round(4),
                  pathway_count: engine.pathways.values.count { |p| p.domain == domain }
                }
                log.debug { "[memory] operation=domain_cognitive_reserve pathways=#{result[:pathway_count]} reserve=#{result[:reserve]}" }
                result
              end

              def most_redundant_pathways(**)
                pathways = engine.most_redundant
                log.debug { "[memory] operation=most_redundant_pathways returned=#{pathways.size}" }
                { success: true, pathways: pathways, count: pathways.size }
              end

              def update_cognitive_reserve(**)
                engine.recover_all
                report = engine.to_h
                log.debug { "[memory] operation=update_cognitive_reserve pathways=#{report[:pathway_count]} healthy=#{report[:healthy_count]}" }
                { success: true }.merge(report)
              end

              def cognitive_reserve_stats(**)
                stats = engine.to_h
                log.debug { "[memory] operation=cognitive_reserve_stats pathways=#{stats[:pathway_count]} failed=#{stats[:failed_count]}" }
                { success: true }.merge(stats)
              end

              private

              def engine
                @engine ||= Helpers::ReserveEngine.new
              end
            end
          end
        end
      end
    end
  end
end
