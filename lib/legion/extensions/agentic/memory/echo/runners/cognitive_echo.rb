# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Echo
          module Runners
            module CognitiveEcho
              include Legion::Logging::Helper

              include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)

              def create_echo(content:, echo_type: :thought, domain: :general, intensity: 0.8, engine: nil, **)
                eng = engine || default_engine
                echo = eng.create_echo(content: content, echo_type: echo_type, domain: domain, intensity: intensity)
                log.debug { "[memory] operation=create_echo created=#{!echo.nil?} intensity=#{echo&.intensity}" }
                { success: true, echo: echo.to_h }
              end

              def reinforce_echo(echo_id:, amount: 0.15, engine: nil, **)
                eng = engine || default_engine
                echo = eng.reinforce_echo(echo_id: echo_id, amount: amount)
                log.debug { "[memory] operation=reinforce_echo found=#{!echo.nil?} intensity=#{echo&.intensity}" }
                return { success: false, error: 'echo not found' } unless echo

                { success: true, echo: echo.to_h }
              end

              def decay_all(engine: nil, **)
                eng = engine || default_engine
                result = eng.decay_all!
                log.debug { "[memory] operation=echo_decay decayed=#{result[:echoes_decayed]} pruned=#{result[:pruned]}" }
                { success: true, **result }
              end

              def active_echoes(engine: nil, **)
                eng = engine || default_engine
                echoes = eng.active_echoes.map(&:to_h)
                log.debug { "[memory] operation=active_echoes returned=#{echoes.size}" }
                { success: true, echoes: echoes, count: echoes.size }
              end

              def priming_echoes(engine: nil, **)
                eng = engine || default_engine
                echoes = eng.priming_echoes.map(&:to_h)
                log.debug { "[memory] operation=priming_echoes returned=#{echoes.size}" }
                { success: true, echoes: echoes, count: echoes.size }
              end

              def interfering_echoes(engine: nil, **)
                eng = engine || default_engine
                echoes = eng.interfering_echoes.map(&:to_h)
                log.debug { "[memory] operation=interfering_echoes returned=#{echoes.size}" }
                { success: true, echoes: echoes, count: echoes.size }
              end

              def echoes_by_domain(domain:, engine: nil, **)
                eng = engine || default_engine
                echoes = eng.echoes_by_domain(domain: domain)
                log.debug { "[memory] operation=echoes_by_domain returned=#{echoes.size}" }
                { success: true, echoes: echoes.map(&:to_h), count: echoes.size }
              end

              def strongest_echoes(limit: 5, engine: nil, **)
                eng = engine || default_engine
                echoes = eng.strongest_echoes(limit: limit).map(&:to_h)
                log.debug { "[memory] operation=strongest_echoes limit=#{limit} returned=#{echoes.size}" }
                { success: true, echoes: echoes }
              end

              def priming_effect(domain:, engine: nil, **)
                eng = engine || default_engine
                effect = eng.priming_effect_for(domain: domain)
                label = Helpers::Constants.label_for(Helpers::Constants::EFFECT_LABELS, effect)
                log.debug { "[memory] operation=priming_effect effect=#{effect} level=#{label}" }
                { success: true, domain: domain.to_sym, priming_effect: effect, effect_label: label }
              end

              def echo_status(engine: nil, **)
                eng = engine || default_engine
                report = eng.echo_report
                log.debug { "[memory] operation=echo_status echoes=#{report[:total_echoes]} active=#{report[:active_count]} priming=#{report[:priming_count]}" }
                { success: true, **report }
              end

              private

              def default_engine
                @default_engine ||= Helpers::EchoEngine.new
              end
            end
          end
        end
      end
    end
  end
end
