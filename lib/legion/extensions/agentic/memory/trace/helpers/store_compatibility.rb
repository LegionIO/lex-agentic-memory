# frozen_string_literal: true

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Existing callers still pass positional arguments. The CLI reads by
            # domain and type, Teams and Coldstart record pairs, and Apollo writes
            # traces. Keep new implementations and all settings on the keyword API.
            module StoreCompatibility
              # Ruby sends an implicit trace hash as keywords. If a positional
              # trace was supplied, extra context must never replace its fields.
              def store(trace = nil, **fields)
                raise ArgumentError, 'trace required' if trace.nil? && fields.empty?

                write_trace(trace: trace.nil? ? fields : trace)
              end

              def get(trace_id, **) = trace(trace_id: trace_id)
              def delete(trace_id, **) = delete_trace(trace_id: trace_id)

              def retrieve_by_type(type, **options)
                traces_by_type(type: type, **options.slice(:min_strength, :limit))
              end

              def retrieve_by_domain(domain_tag, **options)
                # SQL and local stores have different default limits.
                traces_by_domain(domain_tag: domain_tag, **options.slice(:min_strength, :limit, :contact))
              end

              def retrieve_associated(trace_id, **options)
                associated_traces(trace_id: trace_id, **options.slice(:min_strength, :limit))
              end

              def record_coactivation(trace_id_a, trace_id_b, **)
                record_coactivation!(trace_id_a: trace_id_a, trace_id_b: trace_id_b)
              end
            end
          end
        end
      end
    end
  end
end
