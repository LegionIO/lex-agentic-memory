# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            class Store
              # A read can be edited and submitted through write_trace. The
              # version survives Hash#dup and #merge but is never a wire field.
              class Record < Hash
                attr_reader :version

                def initialize(fields:, **)
                  super()
                  publish(fields: fields)
                end

                def detached(**)
                  dup.transform_values! { |value| copy(value, immutable: false) }
                end

                def revised(fields:, **)
                  dup.publish(fields: fields)
                end

                protected

                def publish(fields:, **)
                  @version = Object.new.freeze
                  fields.each { |key, value| self[key] = copy(value, immutable: true) }
                  freeze
                end

                private

                def copy(value, immutable:)
                  result = case value
                           when Hash then value.transform_values { |item| copy(item, immutable: immutable) }
                           when Array then value.map { |item| copy(item, immutable: immutable) }
                           when String, Time then immutable && value.frozen? ? value : value.dup
                           else return value
                           end
                  immutable ? result.freeze : result
                end
              end

              # Keep insertion order while sharing unchanged pages between
              # snapshots. The final page accepts new IDs without copying the
              # entire index on every insert.
              class Index
                Cursor = ::Data.define(:origin, :offset, :finish)
                private_constant :Cursor

                attr_reader :size

                def initialize(entries:, page_size:, **)
                  @page_size = page_size
                  @origin = Object.new.freeze
                  @locations = {}
                  @pages = [{}]
                  @slots = [[]]
                  @size = 0
                  entries.each { |id, value| self[id] = value }
                end

                def initialize_copy(other)
                  super
                  @pages = @pages.dup
                  @slots = @slots.dup
                end

                def freeze
                  return self if frozen?

                  @pages.each(&:freeze)
                  @pages.freeze
                  @slots.each(&:freeze)
                  @slots.freeze
                  @locations.freeze
                  super
                end

                def [](id)
                  @pages[@locations.fetch(id, @pages.size - 1)][id]
                end

                def fetch(id:, **)
                  @pages[@locations.fetch(id, @pages.size - 1)].fetch(id)
                end

                def key?(id:, **) = !self[id].nil?

                def []=(id, value)
                  offset = @locations.fetch(id, @pages.size - 1)
                  page = @pages[offset]
                  unless page.key?(id)
                    if @slots[offset].size >= @page_size
                      @locations = @locations.dup if @locations.frozen?
                      page.each_key { |key| @locations[key] = offset }
                      offset = @pages.size
                      @pages << {}
                      @slots << []
                    end
                    writable_slots(offset) << id
                    @size += 1
                  end
                  writable_page(offset)[id] = value
                end

                def remove!(id:, **)
                  offset = @locations.fetch(id, @pages.size - 1)
                  return unless @pages[offset].key?(id)

                  if @locations.key?(id)
                    @locations = @locations.dup if @locations.frozen?
                    @locations.delete(id)
                  end
                  writable_page(offset).delete(id)
                  slots = writable_slots(offset)
                  slots[slots.index(id)] = nil
                  @size -= 1
                end

                # Charge deleted positions against the same budget. Appends
                # cannot extend a running cycle, even after a delete and reinsert.
                def maintenance_page(limit:, cursor: nil, **)
                  raise ArgumentError, 'maintenance limit must be positive' unless limit.is_a?(Integer) && limit.positive?

                  active = cursor.is_a?(Cursor) && cursor.origin.equal?(@origin)
                  offset = active ? cursor.offset : 0
                  finish = active ? cursor.finish : ((@slots.size - 1) * @page_size) + @slots.last.size
                  examined = [limit, finish - offset].min
                  records = examined.times.filter_map do |index|
                    page, slot = (offset + index).divmod(@page_size)
                    id = @slots[page][slot]
                    @pages[page][id] if id
                  end
                  offset += examined
                  following = Cursor.new(@origin, offset, finish) if offset < finish
                  [records, following, examined]
                end

                def updated(entries:, **)
                  dup.tap { |copy| entries.each { |id, value| copy[id] = value } }
                end

                def each(**, &) = @pages.each { |page| page.each(&) }
                def keys(**) = @pages.flat_map(&:keys)
                def values(**) = @pages.flat_map(&:values)
                def to_h(**) = @pages.each_with_object({}) { |page, result| result.merge!(page) }.freeze

                private

                def writable_page(offset)
                  page = @pages[offset]
                  page.frozen? ? @pages[offset] = page.dup : page
                end

                def writable_slots(offset)
                  slots = @slots[offset]
                  slots.frozen? ? @slots[offset] = slots.dup : slots
                end
              end

              # Readers take one generation. Only private copies may be changed.
              # A submitted generation remains pending until its outer commit.
              View = ::Data.define(:traces, :associations, :rows, :dirty, :deleted, :evictions, :links, :delete_owner, :submitted, :committing) do
                def initialize(**fields)
                  super(**fields.transform_values!(&:freeze))
                end

                def removing?(id:, **)
                  committing && committing[:changes][id] == :prune
                end

                def pending?
                  !submitted.nil? || dirty.any? || deleted.any? || links.any? || !committing.nil?
                end
              end
              private_constant :View
            end
          end
        end
      end
    end
  end
end
