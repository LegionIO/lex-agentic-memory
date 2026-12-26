# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module Agentic
      module Memory
        module SemanticPriming
          module Runners
            module SemanticPriming
              include Legion::Logging::Helper

              include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)

              def add_node(label:, node_type: :concept, engine: nil, **)
                eng = engine || default_engine
                node = eng.add_node(label: label, node_type: node_type)
                log.debug { "[memory] operation=add_node created=#{!node.nil?} activation=#{node&.activation}" }
                { success: true, node: node.to_h }
              end

              def remove_node(node_id:, engine: nil, **)
                eng = engine || default_engine
                node = eng.remove_node(node_id: node_id)
                log.debug { "[memory] operation=remove_node removed=#{!node.nil?}" }
                return { success: false, error: 'node not found' } unless node

                { success: true, removed: node.to_h }
              end

              def connect_nodes(source_id:, target_id:, weight: nil, engine: nil, **)
                eng = engine || default_engine
                w = weight || Helpers::Constants::DEFAULT_WEIGHT
                conn = eng.connect(source_id: source_id, target_id: target_id, weight: w)
                log.debug { "[memory] operation=connect_nodes connected=#{!conn.nil?} weight=#{conn&.weight}" }
                return { success: false, error: 'invalid nodes or self-connection' } unless conn

                { success: true, connection: conn.to_h }
              end

              def prime(node_id:, amount: nil, engine: nil, **)
                eng = engine || default_engine
                amt = amount || Helpers::Constants::PRIMING_BOOST
                node = eng.prime_node(node_id: node_id, amount: amt)
                log.debug { "[memory] operation=prime found=#{!node.nil?} activation=#{node&.activation} primes=#{node&.prime_count}" }
                return { success: false, error: 'node not found' } unless node

                { success: true, node: node.to_h }
              end

              def prime_and_spread(node_id:, amount: nil, depth: nil, engine: nil, **)
                eng = engine || default_engine
                amt = amount || Helpers::Constants::PRIMING_BOOST
                d = depth || Helpers::Constants::MAX_SPREAD_DEPTH
                result = eng.prime_and_spread(node_id: node_id, amount: amt, depth: d)
                log.debug { "[memory] operation=prime_and_spread found=#{!result.nil?} depth=#{d} activated=#{result ? result[:spread].size : 0}" }
                return { success: false, error: 'node not found' } unless result

                { success: true, **result }
              end

              def spread_activation(source_id:, depth: nil, engine: nil, **)
                eng = engine || default_engine
                d = depth || Helpers::Constants::MAX_SPREAD_DEPTH
                result = eng.spread_activation(source_id: source_id, depth: d)
                log.debug { "[memory] operation=spread_activation found=#{!result.nil?} depth=#{d} activated=#{result&.size || 0}" }
                return { success: false, error: 'node not found' } unless result

                { success: true, activated: result }
              end

              def decay(engine: nil, **)
                eng = engine || default_engine
                result = eng.decay_all!
                log.debug { "[memory] operation=priming_decay decayed=#{result[:nodes_decayed]} connections=#{result[:connections_remaining]}" }
                { success: true, **result }
              end

              def reset(engine: nil, **)
                eng = engine || default_engine
                result = eng.reset_all!
                log.debug { "[memory] operation=reset nodes_reset=#{result[:nodes_reset]}" }
                { success: true, **result }
              end

              def find_node(label:, engine: nil, **)
                eng = engine || default_engine
                node = eng.find_node_by_label(label: label)
                log.debug { "[memory] operation=find_node found=#{!node.nil?} activation=#{node&.activation}" }
                return { success: false, error: 'node not found' } unless node

                { success: true, node: node.to_h }
              end

              def neighbors(node_id:, engine: nil, **)
                eng = engine || default_engine
                nodes = eng.neighbors(node_id: node_id)
                log.debug { "[memory] operation=neighbors returned=#{nodes.size}" }
                { success: true, neighbors: nodes.map(&:to_h) }
              end

              def primed_nodes(engine: nil, **)
                eng = engine || default_engine
                nodes = eng.primed_nodes.map(&:to_h)
                log.debug { "[memory] operation=primed_nodes returned=#{nodes.size}" }
                { success: true, nodes: nodes }
              end

              def most_primed(limit: 5, engine: nil, **)
                eng = engine || default_engine
                nodes = eng.most_primed(limit: limit).map(&:to_h)
                log.debug { "[memory] operation=most_primed limit=#{limit} returned=#{nodes.size}" }
                { success: true, nodes: nodes }
              end

              def priming_report(engine: nil, **)
                eng = engine || default_engine
                report = eng.priming_report
                log.debug do
                  "[memory] operation=priming_report nodes=#{report[:total_nodes]} connections=#{report[:total_connections]} " \
                    "density=#{report[:network_density]} average_weight=#{report[:average_weight]}"
                end
                { success: true, report: report }
              end

              def status(engine: nil, **)
                eng = engine || default_engine
                stats = eng.to_h
                log.debug { "[memory] operation=status nodes=#{stats[:total_nodes]} primed=#{stats[:primed_count]} active=#{stats[:active_count]}" }
                { success: true, **stats }
              end

              private

              def default_engine
                @default_engine ||= Helpers::PrimingNetwork.new
              end
            end
          end
        end
      end
    end
  end
end
