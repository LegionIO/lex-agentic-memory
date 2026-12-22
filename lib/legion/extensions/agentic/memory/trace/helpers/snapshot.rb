# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/storage'
require 'digest/sha2'
require 'time'
require 'monitor'
require 'msgpack'
require 'fileutils'
require 'securerandom'
require 'tempfile'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            module Snapshot
              SCHEMA_VERSION = 2
              RUNTIME_KEYS = %i[agent_id schema_version timestamp memory_traces].freeze
              PRIVATE_FIELDS = %w[self_session scope identity principal_id owner_id partner_id].freeze

              @hook_lock = Monitor.new

              class << self
                include Legion::Logging::Helper

                # The host supplies its current, already authorized scope after
                # discovery. A serialized startup notification carries no authority.
                def bind_boot!(boot:, **)
                  @hook_lock.synchronize do
                    return { success: false, bound: false, reason: :checkpoint_pending } if @pending_boot

                    detach_hooks
                    @active_boot = nil
                    return { success: true, bound: false } if boot.nil?
                    return { success: false, bound: false, reason: :invalid_boot } unless valid_host_boot?(boot: boot)

                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.lifecycle!(snapshot: config[:snapshot], pre_compact: config[:pre_compact])
                    policy = config[:snapshot]
                    return { success: true, bound: false } unless policy[:enabled]

                    generation = boot[:generation]
                    return { success: false, bound: false, reason: :retired_boot } if @retired_generation.equal?(generation)

                    current = { agent_id: boot[:agent_id].dup.freeze, generation: generation }.freeze
                    if @last_boot && @last_boot[:generation].equal?(generation)
                      return { success: false, bound: false, reason: :agent_mismatch } unless current == @last_boot

                      @active_boot = @last_boot
                      return { success: true, bound: true, restored: false }
                    end

                    result = activate_boot(boot: current, policy: policy)
                    return { success: false, bound: false, reason: result[:reason] } unless @active_boot

                    @last_boot = current
                    { success: true, bound: true, restored: result&.fetch(:success) == true }
                  end
                end

                # Event-only integrations opt in explicitly with their trusted
                # bus. A managed boot and a pending drain cannot be replaced.
                def register_hooks(events:, **)
                  @hook_lock.synchronize do
                    return false if @pending_boot || @active_boot&.key?(:generation)

                    detach_hooks
                    @active_boot = nil
                    @event_bus = events
                    registration = {}
                    @hooks = registration
                    registration['gaia.started'] = events.on('gaia.started') do |event|
                      dispatch_hook(registration: registration) { |config| bind_event_agent(event: event, config: config) }
                    end
                    registration['service.shutting_down'] = events.on('service.shutting_down') do |event|
                      next if event[:checkpoint_deferred] == true

                      dispatch_hook(registration: registration) { |config| save_bound_agent(event: event, config: config) }
                    end
                    true
                  end
                end

                # Match the same boot immediately before draining. Retrying a
                # prepared checkpoint never needs to consult a stopped host.
                def prepare_checkpoint(boot: nil, **)
                  @hook_lock.synchronize do
                    return true if @pending_boot
                    return false unless @active_boot

                    if @active_boot.key?(:generation)
                      return false unless valid_host_boot?(boot: boot) && @active_boot[:generation].equal?(boot[:generation])
                      return false unless @active_boot[:agent_id] == boot[:agent_id]
                    elsif boot
                      return false
                    end

                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.lifecycle!(snapshot: config[:snapshot], pre_compact: config[:pre_compact])
                    return false unless config[:snapshot][:enabled] && config[:snapshot][:auto_save_on_shutdown]

                    @pending_boot = @active_boot
                    true
                  end
                end

                def checkpoint_after_drain(**)
                  @hook_lock.synchronize do
                    return { success: true } unless @pending_boot

                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.lifecycle!(snapshot: config[:snapshot], pre_compact: config[:pre_compact])
                    policy = config[:snapshot]
                    if policy[:enabled] && policy[:auto_save_on_shutdown]
                      result = save_snapshot(agent_id: @pending_boot[:agent_id], runtime: true)
                      return { success: false, reason: :checkpoint_not_acknowledged } unless result.is_a?(Hash)
                      return result unless result[:success] == true
                    end
                    @retired_generation = @pending_boot[:generation] if @pending_boot.key?(:generation)
                    @last_boot = nil if @last_boot.equal?(@pending_boot)
                    @active_boot = nil if @active_boot == @pending_boot
                    @pending_boot = nil
                    { success: true }
                  end
                end

                def save_snapshot(agent_id:, runtime: false, **)
                  unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: agent_id)
                    return { success: false, reason: :invalid_agent }
                  end

                  state = runtime ? runtime_state(agent_id: agent_id) : gather_state(agent_id)
                  return { success: false, reason: :local_store_unavailable } unless state

                  bytes = sign_data(::MessagePack.pack(serializable(state)), agent_id)
                  dir = snapshot_dir(agent_id)
                  FileUtils.mkdir_p(dir, mode: 0o700)
                  filename = "#{'gaia-' if runtime}#{Time.now.utc.strftime('%Y%m%d%H%M%S%6N')}_#{SecureRandom.hex(4)}.snapshot"
                  path = File.join(dir, filename)
                  # A failed write cannot become the latest recovery image.
                  ::Tempfile.create('.pending-', dir) do |file|
                    file.binmode.write(bytes)
                    file.fsync
                    File.rename(file.path, path)
                  end
                  File.open(dir, File::RDONLY, &:fsync)

                  prune_snapshots(agent_id: agent_id, runtime: runtime)
                  { success: true, path: path, size: bytes.bytesize }
                rescue SystemCallError, IOError, Sequel::Error, Legion::JSON::ParseError => e
                  handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                   level: :warn, operation: :memory_snapshot_save)
                  { success: false, reason: :storage_error }
                end

                def restore_snapshot(agent_id:, runtime: false, **)
                  unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: agent_id)
                    return { success: false, reason: :invalid_agent }
                  end

                  path = latest_snapshot_path(agent_id, runtime: runtime)
                  return { success: false, reason: :no_snapshot } unless path

                  raw = File.binread(path)
                  return { success: false, reason: :too_small } if raw.bytesize < 65

                  signature = raw[-64..]
                  packed = raw[0..-65]

                  return { success: false, reason: :invalid_signature } unless verify_data(packed, signature, agent_id)

                  state = ::MessagePack.unpack(packed, symbolize_keys: true)
                  reason = invalid_snapshot_reason(state: state, agent_id: agent_id, runtime: runtime)
                  return { success: false, reason: reason } if reason

                  if runtime
                    result = restore_runtime_state(agent_id: agent_id, traces: state[:memory_traces])
                    return result unless result[:success]
                  elsif !distribute_state(state)
                    return { success: false, reason: :restore_failed }
                  end
                  { success: true, agent_id: agent_id, timestamp: state[:timestamp] }
                rescue SystemCallError, IOError, Sequel::Error, ::MessagePack::UnpackError, Legion::JSON::ParseError,
                       Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict => e
                  handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                   level: :warn, operation: :memory_snapshot_restore)
                  { success: false, reason: :error }
                end

                def list_snapshots(agent_id:, runtime: false, **)
                  unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: agent_id)
                    return { success: false, reason: :invalid_agent }
                  end

                  files = snapshot_paths(agent_id: agent_id, runtime: runtime).map do |file|
                    { filename: File.basename(file), size: File.size(file), mtime: File.mtime(file) }
                  end
                  { success: true, snapshots: files }
                end

                def prune_snapshots(agent_id:, max_count: Legion::Extensions::Agentic::Memory.settings[:snapshot][:max_count],
                                    runtime: false, **)
                  unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: agent_id)
                    return { success: false, reason: :invalid_agent }
                  end

                  files = snapshot_paths(agent_id: agent_id, runtime: runtime)
                  excess = files.size - max_count
                  return { success: true, pruned: 0 } if excess <= 0

                  files.first(excess).each { |file| File.delete(file) }
                  { success: true, pruned: excess }
                end

                private

                def dispatch_hook(registration:)
                  @hook_lock.synchronize do
                    next unless @hooks.equal?(registration)

                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.lifecycle!(snapshot: config[:snapshot], pre_compact: config[:pre_compact])
                    yield config
                  end
                end

                def valid_host_boot?(boot:)
                  return false unless boot.is_a?(Hash) && boot[:agent_id].is_a?(String)

                  token = boot[:generation]
                  token.instance_of?(Object) && token.frozen? &&
                    Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: boot[:agent_id])
                end

                def detach_hooks
                  @hooks&.each { |name, callback| @event_bus.off(name, callback) }
                  @hooks = nil
                  @event_bus = nil
                end

                def bind_event_agent(event:, config:)
                  return { success: false, reason: :checkpoint_pending } if @pending_boot

                  id = event.fetch(:agent_id, config[:agent_id])
                  valid = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: id)
                  boot = { agent_id: id.to_s.dup.freeze }.freeze if valid && config[:snapshot][:enabled]
                  return { success: false, reason: :already_bound } if boot && boot == @active_boot

                  @active_boot = nil
                  activate_boot(boot: boot, policy: config[:snapshot]) if boot
                end

                # Never arm a future save over unreadable recovery state.
                def activate_boot(boot:, policy:)
                  if policy[:auto_restore_on_boot]
                    result = restore_snapshot(agent_id: boot[:agent_id], runtime: true)
                    return { success: false, reason: :restore_not_acknowledged } unless result.is_a?(Hash)

                    skipped = result[:success] == false && %i[no_snapshot existing_state].include?(result[:reason])
                    return result unless result[:success] == true || skipped
                  end
                  @active_boot = boot
                  result
                end

                def save_bound_agent(event:, config:)
                  return if @pending_boot

                  boot = @active_boot
                  @active_boot = nil
                  return unless boot && config[:snapshot][:enabled] && config[:snapshot][:auto_save_on_shutdown]
                  return if event[:agent_id] && event[:agent_id].to_s != boot[:agent_id]

                  save_snapshot(agent_id: boot[:agent_id], runtime: true)
                end

                def snapshot_dir(agent_id)
                  base = Legion::Extensions::Agentic::Memory.settings[:snapshot][:directory]
                  path = File.join(File.expand_path(base), Digest::SHA256.hexdigest(agent_id.to_s))
                  raise IOError, 'snapshot directory must not be a symbolic link' if File.symlink?(path)

                  path
                end

                def snapshot_paths(agent_id:, runtime:)
                  dir = snapshot_dir(agent_id)
                  return [] unless Dir.exist?(dir)

                  pattern = runtime ? 'gaia-*.snapshot' : '[0-9]*.snapshot'
                  Dir.glob(pattern, base: dir).filter_map do |name|
                    path = File.join(dir, name)
                    path if !File.symlink?(path) && File.file?(path)
                  end
                end

                def latest_snapshot_path(agent_id, runtime:)
                  snapshot_paths(agent_id: agent_id, runtime: runtime).last
                end

                def serializable(value)
                  case value
                  when Time then value.getutc.iso8601(6)
                  when Hash then value.transform_values { |entry| serializable(entry) }
                  when Array then value.map { |entry| serializable(entry) }
                  else value
                  end
                end

                def invalid_snapshot_reason(state:, agent_id:, runtime:)
                  return :invalid_state unless state.is_a?(Hash) && state[:memory_traces].is_a?(Array)
                  return :agent_mismatch unless state[:agent_id].to_s == agent_id.to_s
                  return :private_trace if state[:memory_traces].any? { |trace| private_trace?(trace: trace) }
                  return :unsupported_schema unless state[:schema_version] == SCHEMA_VERSION
                  return unless runtime
                  return :unscoped_state unless (state.keys - RUNTIME_KEYS).empty?
                  return :agent_mismatch unless state[:memory_traces].all? { |trace| trace[:partition_id] == agent_id.to_s }

                  nil
                end

                # The standalone Self, mood and trust bridges have no principal
                # argument. They cannot participate in GAIA lifecycle recovery.
                def runtime_state(agent_id:)
                  return unless Legion::Extensions::Agentic::Memory::Trace.local_database

                  store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: agent_id)
                  traces = store.all_traces.reject { |trace| private_trace?(trace: trace) }
                  { agent_id: agent_id, schema_version: SCHEMA_VERSION, timestamp: Time.now.utc.iso8601, memory_traces: traces }
                end

                def restore_runtime_state(agent_id:, traces:)
                  db = Legion::Extensions::Agentic::Memory::Trace.local_database
                  return { success: false, reason: :local_store_unavailable } unless db

                  db.transaction(mode: :immediate) do
                    scope = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(agent_id: agent_id)
                    next { success: false, reason: :existing_state } unless scope.rows(db: db).empty?

                    store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: agent_id)
                    next { success: false, reason: :restore_failed } unless store.restore_traces!(traces: traces)

                    { success: true }
                  end
                end

                def gather_state(agent_id)
                  state = { agent_id: agent_id, schema_version: SCHEMA_VERSION, timestamp: Time.now.utc.iso8601 }

                  store = Legion::Extensions::Agentic::Memory::Trace.shared_store
                  traces = store.all_traces
                  traces = traces.values if traces.is_a?(Hash)
                  state[:memory_traces] = traces.reject { |trace| private_trace?(trace: trace) }

                  # NOTE: lex-agentic-self must implement these module-level methods for
                  # personality and reflection state to be included in snapshots:
                  #   Legion::Extensions::Agentic::Self.personality_snapshot => Hash
                  #   Legion::Extensions::Agentic::Self.reflection_snapshot  => Array
                  #   Legion::Extensions::Agentic::Self.restore_personality(data: state)
                  #   Legion::Extensions::Agentic::Self.restore_reflections(data: history)
                  state[:personality_state] =
                    if defined?(Legion::Extensions::Agentic::Self) &&
                       Legion::Extensions::Agentic::Self.respond_to?(:personality_snapshot)
                      Legion::Extensions::Agentic::Self.personality_snapshot
                    else
                      log.warn '[snapshot] Legion::Extensions::Agentic::Self.personality_snapshot unavailable — personality state skipped'
                      {}
                    end

                  # NOTE: lex-agentic-affect must implement these module-level methods for
                  # mood state to be included in snapshots:
                  #   Legion::Extensions::Agentic::Affect.mood_snapshot => Hash
                  #   Legion::Extensions::Agentic::Affect.restore_mood(state)
                  state[:mood_state] =
                    if defined?(Legion::Extensions::Agentic::Affect) &&
                       Legion::Extensions::Agentic::Affect.respond_to?(:mood_snapshot)
                      Legion::Extensions::Agentic::Affect.mood_snapshot
                    else
                      log.warn '[snapshot] Legion::Extensions::Agentic::Affect.mood_snapshot unavailable — mood state skipped'
                      {}
                    end

                  state[:trust_scores] =
                    if defined?(Legion::Mesh) && Legion::Mesh.respond_to?(:trust_snapshot)
                      Legion::Mesh.trust_snapshot
                    else
                      {}
                    end

                  state[:reflection_history] =
                    if defined?(Legion::Extensions::Agentic::Self) &&
                       Legion::Extensions::Agentic::Self.respond_to?(:reflection_snapshot)
                      Legion::Extensions::Agentic::Self.reflection_snapshot
                    else
                      log.warn '[snapshot] Legion::Extensions::Agentic::Self.reflection_snapshot unavailable — reflection history skipped'
                      []
                    end

                  state
                end

                def private_trace?(trace:)
                  return true unless trace.is_a?(Hash)
                  return true unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.public_trace?(trace: trace)

                  private_fields?(value: trace, depth: 0)
                end

                def private_fields?(value:, depth:)
                  # Skip cyclic or excessively nested records when ownership is unclear.
                  return true if depth >= 64

                  case value
                  when Hash
                    value.any? do |key, item|
                      PRIVATE_FIELDS.include?(key.to_s) || private_fields?(value: item, depth: depth + 1)
                    end
                  when Array
                    value.any? { |item| private_fields?(value: item, depth: depth + 1) }
                  else
                    false
                  end
                end

                def distribute_state(state)
                  return false unless restore_memory_traces(state[:memory_traces])
                  return false if restore_personality(state[:personality_state]) == false

                  restore_mood(state[:mood_state])
                  restore_trust_scores(state[:trust_scores])
                  restore_reflections(state[:reflection_history]) != false
                end

                def restore_memory_traces(traces)
                  return unless traces

                  store = Legion::Extensions::Agentic::Memory::Trace.shared_store
                  if store.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)
                    store.restore_traces!(traces: traces)
                  else
                    return false unless traces.all? { |trace| store.write_trace(trace: trace) == trace[:trace_id] }

                    store.flush
                    true
                  end
                end

                def restore_personality(personality_state)
                  return unless personality_state && !personality_state.empty?

                  unless defined?(Legion::Extensions::Agentic::Self) &&
                         Legion::Extensions::Agentic::Self.respond_to?(:restore_personality)
                    log.warn '[snapshot] Legion::Extensions::Agentic::Self.restore_personality unavailable — personality state not restored'
                    return
                  end

                  Legion::Extensions::Agentic::Self.restore_personality(data: personality_state)
                end

                def restore_mood(mood_state)
                  return unless mood_state && !mood_state.empty?

                  unless defined?(Legion::Extensions::Agentic::Affect) &&
                         Legion::Extensions::Agentic::Affect.respond_to?(:restore_mood)
                    log.warn '[snapshot] Legion::Extensions::Agentic::Affect.restore_mood unavailable — mood state not restored'
                    return
                  end

                  Legion::Extensions::Agentic::Affect.restore_mood(mood_state)
                end

                def restore_trust_scores(trust_scores)
                  return unless trust_scores && !trust_scores.empty?
                  return unless defined?(Legion::Mesh) && Legion::Mesh.respond_to?(:restore_trust)

                  Legion::Mesh.restore_trust(trust_scores)
                end

                def restore_reflections(reflection_history)
                  return unless reflection_history && !reflection_history.empty?

                  unless defined?(Legion::Extensions::Agentic::Self) &&
                         Legion::Extensions::Agentic::Self.respond_to?(:restore_reflections)
                    log.warn '[snapshot] Legion::Extensions::Agentic::Self.restore_reflections unavailable — reflection history not restored'
                    return
                  end

                  Legion::Extensions::Agentic::Self.restore_reflections(data: reflection_history)
                end

                # Some hosts add signing methods to Crypt. The gem itself does
                # not expose this provider. Never accept a checksum in signed mode.
                def sign_data(data, _agent_id)
                  if defined?(Legion::Crypt.ed25519_sign)
                    data + Legion::Crypt.ed25519_sign(data)
                  else
                    data + Digest::SHA512.digest(data)
                  end
                end

                def verify_data(data, signature, _agent_id)
                  if defined?(Legion::Crypt.ed25519_verify)
                    Legion::Crypt.ed25519_verify(data, signature)
                  else
                    signature == Digest::SHA512.digest(data)
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
