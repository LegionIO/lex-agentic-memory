# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Compression
          module Runners
            module CognitiveCompression
              include Legion::Logging::Helper

              include Helpers::Constants

              include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)

              def store_chunk(label:, engine: nil, chunk_type: :semantic, original_size: 1.0, **)
                eng = engine || default_engine
                chunk = eng.store_chunk(label: label, chunk_type: chunk_type, original_size: original_size)
                log.debug { "[memory] operation=store_chunk original_size=#{chunk.original_size} stored_size=#{chunk.compressed_size}" }
                { success: true, chunk: chunk.to_h }
              end

              def compress_chunk(chunk_id:, engine: nil, amount: COMPRESSION_RATE, **)
                eng = engine || default_engine
                result = eng.compress_chunk(chunk_id: chunk_id, amount: amount)
                log.debug { "[memory] operation=compress_chunk found=#{!result.nil?} stored_size=#{result&.compressed_size} fidelity=#{result&.fidelity}" }
                return { success: false, error: 'chunk not found' } unless result

                { success: true, chunk: result.to_h }
              end

              def decompress_chunk(chunk_id:, engine: nil, amount: COMPRESSION_RATE, **)
                eng = engine || default_engine
                result = eng.decompress_chunk(chunk_id: chunk_id, amount: amount)
                log.debug { "[memory] operation=decompress_chunk found=#{!result.nil?} stored_size=#{result&.compressed_size}" }
                return { success: false, error: 'chunk not found' } unless result

                { success: true, chunk: result.to_h }
              end

              def abstract_chunks(chunk_ids:, abstraction_label:, engine: nil, **)
                eng = engine || default_engine
                result = eng.abstract_chunks(chunk_ids: chunk_ids, abstraction_label: abstraction_label)
                log.debug { "[memory] operation=abstract_chunks requested=#{chunk_ids.size} created=#{!result.nil?} size=#{result&.compressed_size}" }
                return { success: false, error: 'no valid chunks' } unless result

                { success: true, abstraction: result.to_h }
              end

              def compress_all(engine: nil, amount: COMPRESSION_RATE, **)
                eng = engine || default_engine
                count = eng.compress_all(amount: amount)
                log.debug { "[memory] operation=compress_all compressed=#{count}" }
                { success: true, compressed_count: count }
              end

              def average_fidelity(engine: nil, **)
                eng = engine || default_engine
                fidelity = eng.average_fidelity
                log.debug { "[memory] operation=average_fidelity fidelity=#{fidelity}" }
                { success: true, fidelity: fidelity }
              end

              def overall_compression_ratio(engine: nil, **)
                eng = engine || default_engine
                ratio = eng.overall_compression_ratio
                log.debug { "[memory] operation=overall_compression_ratio ratio=#{ratio}" }
                { success: true, ratio: ratio }
              end

              def compression_report(engine: nil, **)
                eng = engine || default_engine
                report = eng.compression_report
                log.debug do
                  "[memory] operation=compression_report chunks=#{report[:total_chunks]} abstractions=#{report[:total_abstractions]} " \
                    "ratio=#{report[:overall_compression_ratio]} fidelity=#{report[:average_fidelity]}"
                end
                { success: true, report: report }
              end

              private

              def default_engine
                @default_engine ||= Helpers::CompressionEngine.new
              end
            end
          end
        end
      end
    end
  end
end
