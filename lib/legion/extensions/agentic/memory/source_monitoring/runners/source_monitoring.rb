# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module Agentic
      module Memory
        module SourceMonitoring
          module Runners
            module SourceMonitoring
              include Legion::Logging::Helper
              include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                          Legion::Extensions::Helpers.const_defined?(:Lex, false)

              def record_source(content_id:, source:, domain: :general, confidence: nil, context: {}, **)
                conf = confidence || Helpers::Constants::DEFAULT_CONFIDENCE
                rec = tracker.record_source(
                  content_id: content_id, source: source.to_sym,
                  domain: domain, confidence: conf, context: context
                )
                log.debug { "[memory] operation=record_source content=#{content_id} source=#{source} recorded=#{!rec.nil?}" }
                if rec
                  { success: true, record: rec.to_h }
                else
                  { success: false, reason: :invalid_or_full }
                end
              end

              def attribute_source(content_id:, **)
                records = tracker.attribute(content_id: content_id)
                log.debug { "[source_monitoring] attribute: content=#{content_id} found=#{records.size}" }
                { success: true, records: records.map(&:to_h), count: records.size }
              end

              def verify_source(record_id:, **)
                rec = tracker.verify_source(record_id: record_id.to_sym)
                log.debug { "[memory] operation=verify_source record=#{record_id} found=#{!rec.nil?}" }
                if rec
                  { success: true, record: rec.to_h }
                else
                  { success: false, reason: :not_found }
                end
              end

              def correct_source(record_id:, new_source:, **)
                rec = tracker.correct_source(record_id: record_id.to_sym, new_source: new_source.to_sym)
                log.debug { "[memory] operation=correct_source record=#{record_id} source=#{new_source} corrected=#{!rec.nil?}" }
                if rec
                  { success: true, record: rec.to_h }
                else
                  { success: false, reason: :not_found_or_invalid }
                end
              end

              def reality_check(content_id:, **)
                result = tracker.reality_check(content_id: content_id)
                log.debug { "[source_monitoring] reality_check: #{content_id} => #{result[:status]}" }
                { success: true, **result }
              end

              def confused_sources(**)
                confused = tracker.confused_records
                log.debug { "[memory] operation=confused_sources returned=#{confused.size}" }
                { success: true, confused: confused, count: confused.size }
              end

              def sources_by_type(source:, **)
                records = tracker.records_by_source(source: source.to_sym)
                log.debug { "[memory] operation=sources_by_type returned=#{records.size}" }
                { success: true, records: records, count: records.size }
              end

              def attribution_accuracy(**)
                accuracy = tracker.attribution_accuracy.round(4)
                log.debug { "[memory] operation=attribution_accuracy accuracy=#{accuracy}" }
                { success: true, accuracy: accuracy }
              end

              def update_source_monitoring(**)
                tracker.decay_all
                retained = tracker.records.size
                log.debug { "[memory] operation=source_monitoring_decay retained=#{retained}" }
                { success: true, records: retained }
              end

              def source_monitoring_stats(**)
                stats = tracker.to_h
                log.debug do
                  "[memory] operation=source_monitoring_stats total=#{stats[:total_records]} verified=#{stats[:verified_count]} " \
                    "confused=#{stats[:confused_count]}"
                end
                { success: true, stats: stats }
              end

              private

              def tracker
                @tracker ||= Helpers::SourceTracker.new
              end
            end
          end
        end
      end
    end
  end
end
