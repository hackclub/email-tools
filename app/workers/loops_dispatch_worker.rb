require "digest"
require "securerandom"
require_relative "../lib/email_normalizer"

class LoopsDispatchWorker
  include Sidekiq::Worker

  sidekiq_options queue: :default

  # Redis semaphore for limiting concurrent jobs
  SEMAPHORE_KEY = "loops_dispatch:semaphore"
  MAX_CONCURRENT = 10  # Upper bound; the effective cap is max_concurrent
  SEMAPHORE_TTL = 3600  # 1 hour safety net for crashed jobs

  BATCH_SIZE = 50  # Process up to 50 emails per run

  # Concurrent dispatch jobs allowed: never more than the Loops requests per
  # second Email Tools may send (LOOPS_RATE_LIMIT_PER_SECOND), so a lowered
  # limit doesn't leave extra jobs parked waiting on the rate limiter.
  def self.max_concurrent
    [ MAX_CONCURRENT, LoopsService.rate_limit_rps ].min
  end

  # Epoch seconds of the latest run, read by SystemAlerts to tell when the
  # dispatcher has stopped running at all.
  HEARTBEAT_KEY = "heartbeat:loops_dispatch"

  def self.record_heartbeat!(redis: REDIS_FOR_RATE_LIMITING, now: Time.current)
    redis.set(HEARTBEAT_KEY, now.to_f.to_s)
  rescue => e
    Rails.logger.warn("LoopsDispatchWorker: could not record heartbeat: #{e.class}")
  end

  def self.last_heartbeat_at(redis: REDIS_FOR_RATE_LIMITING)
    value = redis.get(HEARTBEAT_KEY)
    value.present? ? value.to_f : nil
  end

  def perform
    self.class.record_heartbeat!

    # Acquire semaphore slot - skip if at limit
    unless acquire_semaphore
      Rails.logger.debug("LoopsDispatchWorker: Skipping - at concurrency limit (#{self.class.semaphore_count}/#{self.class.max_concurrent})")
      return 0
    end

    begin
      # Recover any envelopes left in `sending` by a crashed worker before dispatching new work
      recover_stale_sending_envelopes!

      # Batch queued envelopes by email; per-email concurrency is coordinated by
      # LoopsWriteLock inside process_email.
      processed_count = 0
      skipped_emails = Set.new

      loop do
        scope = LoopsOutboxEnvelope.ready_to_dispatch
        scope = scope.where.not(email_normalized: skipped_emails.to_a) if skipped_emails.any?
        envelopes = scope.order(:created_at).limit(BATCH_SIZE).to_a

        break if envelopes.empty?

        # Group by email and process each email
        envelopes_by_email = envelopes.group_by(&:email_normalized)

        envelopes_by_email.each do |email_normalized, _email_envelopes|
          if process_email(email_normalized)
            processed_count += 1
          else
            skipped_emails << email_normalized
          end
        end
      end

      processed_count
    ensure
      # Always release semaphore, even if job crashes
      release_semaphore
    end
  end

  # Redis semaphore methods for limiting concurrent execution

  # Get the current number of concurrent LoopsDispatchWorker jobs
  def self.semaphore_count
    redis = REDIS_FOR_RATE_LIMITING
    redis.scard(SEMAPHORE_KEY).to_i
  rescue => e
    Rails.logger.warn("LoopsDispatchWorker: Failed to check semaphore count: #{e.message}")
    0
  end

  # Try to acquire a semaphore slot (returns true if acquired, false if at limit)
  # Public so tests can access it
  def acquire_semaphore
    redis = REDIS_FOR_RATE_LIMITING
    jid = @jid || self.jid || SecureRandom.hex(12)
    self.semaphore_jid = jid  # Store for release

    # Use Lua script for atomic check-and-add
    # This ensures we don't exceed max_concurrent even with concurrent requests
    script = <<~LUA
      local key = KEYS[1]
      local jid = ARGV[1]
      local max_concurrent = tonumber(ARGV[2])
      local ttl = tonumber(ARGV[3])

      local count = redis.call('SCARD', key)

      if count < max_concurrent then
        redis.call('SADD', key, jid)
        redis.call('EXPIRE', key, ttl)
        return 1
      else
        return 0
      end
    LUA

    result = redis.eval(script, keys: [ SEMAPHORE_KEY ], argv: [ jid, self.class.max_concurrent.to_s, SEMAPHORE_TTL.to_s ])
    result == 1
  rescue => e
    Rails.logger.warn("LoopsDispatchWorker: Failed to acquire semaphore: #{e.message}")
    false
  end

  # Release semaphore slot
  # Public so tests can access it
  def release_semaphore
    redis = REDIS_FOR_RATE_LIMITING
    jid = semaphore_jid || @jid || self.jid || SecureRandom.hex(12)
    redis.srem(SEMAPHORE_KEY, jid)
  rescue => e
    Rails.logger.warn("LoopsDispatchWorker: Failed to release semaphore: #{e.message}")
  end

  def self.recover_stale_sending_envelopes!(stale_after: LoopsOutboxEnvelope::STALE_SENDING_AFTER)
    new.recover_stale_sending_envelopes!(stale_after: stale_after)
  end

  # Sweep envelopes stuck in `sending` longer than `stale_after` (e.g. after a worker crash
  # or post-confirm DB failure). Acquires per-email LoopsWriteLock so live workers are never
  # disturbed, checks live Loops state, and either writes the missing audits/baselines and
  # marks the envelopes sent, or requeues them if Loops does not reflect the write.
  def recover_stale_sending_envelopes!(stale_after: LoopsOutboxEnvelope::STALE_SENDING_AFTER)
    cutoff = Time.current - stale_after
    summary = { recovered: 0, requeued: 0, errors: 0 }

    emails = LoopsOutboxEnvelope.stale_sending(cutoff)
                                .distinct
                                .limit(BATCH_SIZE)
                                .pluck(:email_normalized)

    emails.each do |email_normalized|
      LoopsWriteLock.try_with_lock(email_normalized) do
        stale = LoopsOutboxEnvelope.stale_sending(cutoff)
                                   .for_email(email_normalized)
                                   .order(:created_at)
                                   .to_a
        next if stale.empty?

        recover_sending_envelopes!(email_normalized, stale, summary)
      end
    end

    summary
  end

  private

  # Store the jid used for semaphore (set during acquire, used during release)
  attr_accessor :semaphore_jid

  def process_email(email_normalized)
    # Acquire per-email advisory lock so concurrent workers cannot interleave writes
    acquired = LoopsWriteLock.try_with_lock(email_normalized) do
      begin
        # Because LoopsWriteLock is held for this email, no live worker can be mid-send.
        # Recover any orphaned `sending` envelopes BEFORE dispatching newer `queued` rows
        # so a newer write cannot overwrite Loops state and lose the earlier audit.
        orphaned_sending = LoopsOutboxEnvelope.sending
                                              .for_email(email_normalized)
                                              .order(:created_at)
                                              .to_a
        if orphaned_sending.any?
          recovery_summary = { recovered: 0, requeued: 0, errors: 0 }
          recover_sending_envelopes!(email_normalized, orphaned_sending, recovery_summary)
          if recovery_summary[:errors] > 0
            Rails.logger.warn("LoopsDispatchWorker: Deferring queued dispatch for #{email_normalized} until orphaned sending envelope(s) recover")
            return true
          end
        end

        # Load all queued envelopes ready for dispatch for this email
        envelopes = LoopsOutboxEnvelope.ready_to_dispatch
                                       .for_email(email_normalized)
                                       .order(:created_at)
                                       .to_a

        return true if envelopes.empty?

        # Self-service envelopes (a person changing their own subscriptions or profile) are
        # explicit intent, so each is sent on its own and skips the sync
        # pipeline's idempotence filter, letting people rejoin lists they left
        self_service_envelopes, envelopes = envelopes.partition(&:self_service?)
        self_service_envelopes.each do |envelope|
          dispatch_self_service_envelope(email_normalized, envelope)
        end
        return true if envelopes.empty?

        # Determine sync_source for this email batch
        sync_source = envelopes.first&.sync_source || SyncSource.find_by(id: envelopes.first&.provenance&.dig("sync_source_id"))

        # Preflight: check if contact exists and load baselines if needed
        # This can raise LoopsService::ApiError or transient transport errors
        begin
          contact_exists = sync_source ? LoopsFieldBaseline.check_contact_existence_and_load_baselines(email_normalized: email_normalized) : true
        rescue => e
          Rails.logger.error("LoopsDispatchWorker: Preflight check failed for #{email_normalized}: #{e.class} - #{e.message}")
          record_envelopes_failure(envelopes, email_normalized: email_normalized, error: e, stage: "preflight_check")
          return true
        end

        # Merge envelopes: combine payloads, latest modified_at wins per field
        merged_payload = merge_envelopes(envelopes)

        # Process mailing lists: idempotence, default list, catalog sync, validation
        process_mailing_lists(merged_payload, email_normalized, sync_source, contact_exists, envelopes)

        # Filter by loops_field_baselines AFTER merging
        filtered_payload = filter_by_baselines(email_normalized, merged_payload)

        if filtered_payload.empty?
          # Nothing to send - mark all as ignored_noop
          envelopes.each { |e| e.update!(status: :ignored_noop, next_attempt_at: nil) }
          return true
        end

        # Apply strategies and prepare payload for Loops API
        loops_payload = apply_strategies(filtered_payload)

        if loops_payload.empty?
          # All fields filtered out by strategy (:upsert skipping nil values)
          envelopes.each { |e| e.update!(status: :ignored_noop, next_attempt_at: nil) }
          return true
        end

        # Persist `sending` state and pre-send snapshot BEFORE calling Loops so a crash
        # or DB failure after Loops confirms can be recovered into audits without loss.
        sending_now = Time.current
        sending_context = build_sync_sending_context(email_normalized, envelopes, filtered_payload, loops_payload)
        LoopsOutboxEnvelope.where(id: envelopes.map(&:id)).update_all(
          status: "sending",
          sending_started_at: sending_now,
          sending_context: sending_context,
          updated_at: sending_now
        )

        # Call LoopsService.update_contact (rate limiting handled internally)
        # All payload data is stored in DB: envelope.payload (what was queued),
        # audit records (what was sent + response), and baselines (what was persisted)
        request_id = nil
        response = nil
        loops_confirmed = false

        begin
          response = LoopsService.update_contact(email: email_normalized, **loops_payload)

          # Fix response parsing: Loops API returns {"success"=>true, "id"=>"..."}
          # Use "id" as request_id if present, otherwise generate UUID
          request_id = response&.dig("id") || response&.dig("request_id") || SecureRandom.uuid

          # Validate that the update actually succeeded
          # Loops API returns {"success"=>true, "id"=>"..."} on success
          unless response && response["success"] == true
            error_msg = "Loops API update did not succeed. Response: #{response.inspect}"
            Rails.logger.error("LoopsDispatchWorker: #{error_msg}")
            raise StandardError.new(error_msg)
          end

          loops_confirmed = true
        rescue => e
          Rails.logger.error("LoopsDispatchWorker: Error updating Loops contact: #{e.class} - #{e.message}")
          Rails.logger.error("LoopsDispatchWorker: Error backtrace: #{e.backtrace.first(5).join("\n")}")

          record_envelopes_failure(
            envelopes,
            email_normalized: email_normalized,
            error: e,
            stage: "update_contact",
            loops_payload_sent: loops_payload,
            response: defined?(response) ? response : nil
          )
          return true
        end

        # In DB transaction: update baselines, create audit records, mark envelopes
        ApplicationRecord.transaction do
          sent_fields = Set.new
          filtered_fields = Set.new

          filtered_payload.each do |field_name, field_data|
            # Skip mailingLists - we handle it separately with individual entries per list subscription
            next if field_name == "mailingLists" || field_name == :mailingLists

            if loops_payload.key?(field_name)
              sent_fields << field_name

              # Find or create baseline and capture old value BEFORE updating
              baseline = LoopsFieldBaseline.find_or_create_baseline(
                email_normalized: email_normalized,
                field_name: field_name
              )
              former_loops_value = baseline.last_sent_value

              # Extract value from field_data (handle both string and symbol keys)
              field_data_hash = field_data.is_a?(Hash) ? field_data : {}
              value_to_send = loops_payload[field_name]  # Use the value that was actually sent to Loops

              # Validate that the API call succeeded before updating baseline
              # This ensures baseline only reflects values that were actually persisted in Loops
              if response && response["success"] == true
                # Update baseline only after confirming successful API update
                baseline.update_sent_value(
                  value: value_to_send,
                  expires_in_days: 90
                )
              else
                Rails.logger.error("LoopsDispatchWorker: NOT updating baseline for #{field_name} - API call did not succeed")
                # Don't update baseline if API call failed
              end

              # Create audit record
              # Find provenance from first envelope (they should all have same provenance per email)
              provenance = envelopes.first.provenance

              # Extract field provenance - match by field name
              field_provenance = provenance["fields"]&.find { |f|
                # Match by field name - map back from loops_field_name to sync source field
                sync_source_field_name = f["sync_source_field_name"]
                sync_source_field_name&.sub(/\ALoops\s*-\s*/i, "") == field_name ||
                field_name == sync_source_field_name
              }

              # Build sync-source-agnostic provenance metadata for audit record
              # This stores sync-source-specific identifiers from the envelope provenance
              audit_provenance = {}

              # Store sync-source-agnostic identifiers
              audit_provenance["sync_source_type"] = provenance["sync_source_type"]

              # Add sync-source-specific metadata if present
              # Metadata comes from sync_source.metadata and includes source_id
              if provenance["sync_source_metadata"]
                # Store the sync-source-specific metadata generically
                # Each sync source type can structure this differently
                audit_provenance["sync_source_metadata"] = provenance["sync_source_metadata"]
              end

              # Create audit record only if API call succeeded
              # Store all debugging data: old/new values, request_id, provenance, response, and payload sent
              if response && response["success"] == true
                # Store response and full payload sent in provenance for debugging
                audit_provenance_with_response = audit_provenance.dup
                audit_provenance_with_response["loops_api_response"] = response
                audit_provenance_with_response["loops_payload_sent"] = loops_payload  # Store full payload that was sent

                LoopsContactChangeAudit.create!(
                  occurred_at: Time.current,
                  email_normalized: email_normalized,
                  field_name: field_name,
                  former_loops_value: former_loops_value,
                  new_loops_value: value_to_send,  # Use the value that was actually sent
                  former_sync_source_value: field_provenance&.dig("former_sync_source_value"),
                  new_sync_source_value: field_provenance&.dig("new_sync_source_value"),
                  strategy: (field_data_hash[:strategy] || field_data_hash["strategy"] || :upsert).to_s,
                  sync_source_id: provenance["sync_source_id"],
                  sync_source_table_id: provenance["sync_source_table_id"],
                  sync_source_record_id: provenance["sync_source_record_id"],
                  sync_source_field_id: field_provenance&.dig("sync_source_field_id"),
                  provenance: audit_provenance_with_response,
                  request_id: request_id
                )
              else
                Rails.logger.warn("LoopsDispatchWorker: NOT creating audit record for #{field_name} - API call did not succeed")
              end
            else
              filtered_fields << field_name
            end
          end

          # Handle mailing lists separately: create subscription records and audit entries
          if response && response["success"] == true && loops_payload.key?("mailingLists")
            # Add mailingLists to sent_fields since it was successfully sent
            sent_fields << "mailingLists"

            mailing_lists_value = loops_payload["mailingLists"]
            if mailing_lists_value.is_a?(Hash)
              now = Time.current
              provenance = envelopes.first.provenance

              mailing_lists_value.each do |list_id, subscribed|
                next unless subscribed == true

                # Create subscription record
                begin
                  subscription = LoopsListSubscription.create!(
                    email_normalized: email_normalized,
                    list_id: list_id
                    # subscribed_at is automatically set by database default
                  )

                  # Find list catalog entry for friendly name
                  loops_list = LoopsList.find_by(loops_list_id: list_id)

                  # Create audit record
                  audit_provenance = {
                    "sync_source_type" => provenance["sync_source_type"],
                    "list" => {
                      "id" => list_id,
                      "name" => loops_list&.name,
                      "is_public" => loops_list&.is_public
                    },
                    "loops_api_response" => response,
                    "loops_payload_sent" => { "mailingLists" => { list_id => true } }
                  }

                  if provenance["sync_source_metadata"]
                    audit_provenance["sync_source_metadata"] = provenance["sync_source_metadata"]
                  end

                  # Find field provenance for mailing lists
                  # Default list and lists added by safety net won't have field provenance - that's OK
                  field_provenance = provenance["fields"]&.find { |f|
                    f["derived_to_loops_field"] == "mailingLists" &&
                    (f["mailing_list_ids"] || []).include?(list_id)
                  }

                  # Create audit record inside the transaction (do not swallow errors;
                  # a rollback leaves the envelope in `sending` for audit recovery).
                  LoopsContactChangeAudit.create!(
                    occurred_at: now,
                    email_normalized: email_normalized,
                    field_name: "mailingList:#{list_id}",
                    former_loops_value: false,
                    new_loops_value: true,
                    former_sync_source_value: field_provenance&.dig("former_sync_source_value"),
                    new_sync_source_value: field_provenance&.dig("new_sync_source_value"),
                    strategy: "subscribe",
                    sync_source_id: provenance["sync_source_id"],
                    sync_source_table_id: provenance["sync_source_table_id"],
                    sync_source_record_id: provenance["sync_source_record_id"],
                    sync_source_field_id: field_provenance&.dig("sync_source_field_id"),
                    provenance: audit_provenance,
                    request_id: request_id
                  )
                rescue ActiveRecord::RecordNotUnique
                  # Already subscribed - skip silently
                  Rails.logger.debug("LoopsDispatchWorker: User #{email_normalized} already subscribed to list #{list_id}")
                end
              end
            end
          end

          # Determine final status based on what was sent vs filtered
          envelopes.each do |envelope|
            envelope_fields = Set.new(envelope.payload.keys)
            envelope_sent_fields = envelope_fields & sent_fields
            envelope_filtered_fields = envelope_fields & filtered_fields

            # Determine status:
            # - If all fields sent → sent
            # - If some sent, some filtered → partially_sent
            # - If all filtered → ignored_noop (shouldn't happen here, but handle it)
            # - If has validation warnings (e.g., invalid list IDs) → partially_sent

            next if envelope.reload.status == "failed"  # Skip if already marked as failed

            # Check for validation warnings (e.g., invalid mailing list IDs)
            has_validation_warnings = envelope.error.present? &&
                                     envelope.error.is_a?(Hash) &&
                                     envelope.error["validation_warnings"].present?

            if envelope_sent_fields.any? && envelope_filtered_fields.empty? && !has_validation_warnings
              # All envelope fields were sent successfully, no validation warnings
              envelope.update!(status: :sent, next_attempt_at: nil, sending_started_at: nil, sending_context: nil)
            elsif envelope_sent_fields.any? || has_validation_warnings
              # Some fields sent, some filtered, or has validation warnings
              envelope.update!(status: :partially_sent, next_attempt_at: nil, sending_started_at: nil, sending_context: nil)
            else
              # All fields filtered (shouldn't happen at this point, but handle it)
              envelope.update!(status: :ignored_noop, next_attempt_at: nil, sending_started_at: nil, sending_context: nil)
            end
          end
        end
      rescue => e
        # Catch any other unexpected errors in the processing pipeline
        Rails.logger.error("LoopsDispatchWorker: Unexpected error processing #{email_normalized}: #{e.class} - #{e.message}")
        Rails.logger.error("LoopsDispatchWorker: Error backtrace: #{e.backtrace.first(10).join("\n")}")

        # If Loops already confirmed the write, keep envelopes in `sending` so the
        # recovery sweep writes the missing audits rather than losing them.
        if defined?(loops_confirmed) && loops_confirmed
          Rails.logger.error("LoopsDispatchWorker: Loops already confirmed write for #{email_normalized}; leaving envelope(s) in sending for audit recovery")
          return true
        end

        if defined?(envelopes) && envelopes && !envelopes.empty?
          already_handled = envelopes.all? do |env|
            begin
              env.reload
              env.status == "failed" || (env.status == "queued" && env.next_attempt_at.present? && env.next_attempt_at > Time.current)
            rescue ActiveRecord::RecordNotFound
              true
            end
          end

          unless already_handled
            record_envelopes_failure(envelopes, email_normalized: email_normalized, error: e, stage: "processing")
          end
        end
        return true
      end
    end

    Rails.logger.debug("LoopsDispatchWorker: Skipping #{email_normalized} - already processing") unless acquired
    acquired
  end

  # Send one self-service envelope. Payload fields:
  # - "subscribed": { value: true/false }
  # - "mailingLists": { value: { list_id => true/false } }
  # - "source", "userGroup": only applied if the contact doesn't exist yet
  # - any other contact field (e.g. profile fields from /profile/edit):
  #   { value: ..., strategy: "upsert" | "override" }
  # Diffs against the contact's live Loops state, sends only what changed, and
  # after Loops confirms writes baselines, list subscriptions and one audit row
  # per changed field. Errors mark the envelope failed without touching the
  # email's other envelopes.
  SELF_SERVICE_SPECIAL_FIELDS = %w[subscribed source userGroup mailingLists].freeze

  def dispatch_self_service_envelope(email_normalized, envelope)
    contact = LoopsService.find_contact(email: email_normalized).first
    desired = envelope.payload
    loops_payload = {}
    changes = []

    if desired.key?("subscribed")
      wanted = desired.dig("subscribed", "value") == true
      current = contact.present? && contact["subscribed"] != false
      if contact.nil? || wanted != current
        loops_payload["subscribed"] = wanted
        changes << { field_name: "subscribed", former: contact ? current : nil, new: wanted, strategy: "override" }
      end
    end

    if contact.nil?
      %w[source userGroup].each do |field|
        value = desired.dig(field, "value")
        next if value.blank?
        loops_payload[field] = value
        changes << { field_name: field, former: nil, new: value, strategy: "upsert" }
      end
    end

    requested_lists = desired.dig("mailingLists", "value") || {}
    if requested_lists.any?
      ensure_catalog_has_lists(requested_lists.keys)
      known = LoopsList.where(loops_list_id: requested_lists.keys).index_by(&:loops_list_id)
      invalid_ids = requested_lists.keys - known.keys
      if invalid_ids.any?
        envelope.update_columns(
          error: (envelope.error || {}).merge(
            "validation_warnings" => {
              "invalid_list_ids" => invalid_ids,
              "message" => "Some mailing list IDs were not found in Loops catalog",
              "occurred_at" => Time.current.iso8601
            }
          ),
          updated_at: Time.current
        )
      end

      memberships = contact&.dig("mailingLists") || {}
      list_changes = {}
      requested_lists.each do |list_id, wanted|
        next unless known.key?(list_id)
        wanted = wanted == true
        current = memberships[list_id] == true
        next if wanted == current
        list_changes[list_id] = wanted
        changes << { field_name: "mailingList:#{list_id}", former: current, new: wanted,
                     strategy: wanted ? "subscribe" : "unsubscribe", list: known[list_id] }
      end
      loops_payload["mailingLists"] = list_changes if list_changes.any?
    end

    desired.each do |field_name, field_data|
      next if SELF_SERVICE_SPECIAL_FIELDS.include?(field_name)
      next unless field_data.is_a?(Hash)

      wanted = field_data["value"]
      strategy = (field_data["strategy"] || "upsert").to_s
      next if strategy == "upsert" && wanted.nil?

      current = contact&.dig(field_name)
      next if (current || "").to_s.strip == (wanted || "").to_s.strip

      loops_payload[field_name] = wanted
      changes << { field_name: field_name, former: current, new: wanted, strategy: strategy }
    end

    if loops_payload.empty?
      envelope.update!(
        status: envelope.error&.dig("validation_warnings").present? ? :partially_sent : :ignored_noop,
        next_attempt_at: nil,
        sending_started_at: nil,
        sending_context: nil
      )
      return
    end

    # Persist `sending` state and pre-send snapshot BEFORE calling Loops so a crash
    # or DB failure after Loops confirms can be recovered into audits without loss.
    sending_now = Time.current
    sending_context = {
      "self_service" => true,
      "loops_payload" => loops_payload,
      "changes" => changes.map do |c|
        entry = {
          "field_name" => c[:field_name],
          "former" => c[:former],
          "new" => c[:new],
          "strategy" => c[:strategy]
        }
        entry["list_id"] = c[:list].loops_list_id if c[:list]
        entry
      end
    }
    envelope.update_columns(
      status: "sending",
      sending_started_at: sending_now,
      sending_context: sending_context,
      updated_at: sending_now
    )

    loops_confirmed = false
    response = LoopsService.update_contact(email: email_normalized, **loops_payload.symbolize_keys)
    unless response && response["success"] == true
      raise StandardError, "Loops API update did not succeed. Response: #{response.inspect}"
    end
    loops_confirmed = true
    request_id = response["id"] || SecureRandom.uuid

    ApplicationRecord.transaction do
      now = Time.current
      changes.each do |change|
        field_name = change[:field_name]
        list = change[:list]

        if list
          # Recorded either way, so the Airtable sync never re-adds someone
          # who removed themselves from a list
          begin
            LoopsListSubscription.find_or_create_by!(email_normalized: email_normalized, list_id: list.loops_list_id)
          rescue ActiveRecord::RecordNotUnique
            # Created concurrently by the sync pipeline
          end
        else
          LoopsFieldBaseline.find_or_create_baseline(email_normalized: email_normalized, field_name: field_name)
                            .update_sent_value(value: change[:new], expires_in_days: 90)
        end

        audit_provenance = envelope.provenance.except("fields").merge(
          "outbox_envelope_id" => envelope.id,
          "loops_api_response" => response,
          "loops_payload_sent" => loops_payload
        )
        if list
          audit_provenance["list"] = { "id" => list.loops_list_id, "name" => list.name, "is_public" => list.is_public }
        end

        LoopsContactChangeAudit.create!(
          occurred_at: now,
          email_normalized: email_normalized,
          field_name: field_name,
          former_loops_value: change[:former],
          new_loops_value: change[:new],
          strategy: change[:strategy],
          sync_source_id: nil,
          is_self_service: true,
          provenance: audit_provenance,
          request_id: request_id
        )
      end

      envelope.update!(
        status: envelope.error&.dig("validation_warnings").present? ? :partially_sent : :sent,
        next_attempt_at: nil,
        sending_started_at: nil,
        sending_context: nil
      )
    end
  rescue => e
    Rails.logger.error("LoopsDispatchWorker: Self-service envelope #{envelope.id} failed for #{email_normalized}: #{e.class} - #{e.message}")
    if defined?(loops_confirmed) && loops_confirmed
      Rails.logger.error("LoopsDispatchWorker: Loops already confirmed self-service envelope #{envelope.id}; leaving in sending for audit recovery")
      return
    end

    will_retry = envelope.record_failure!(
      error: e,
      stage: "self_service",
      loops_payload_sent: defined?(loops_payload) ? loops_payload : nil
    )
    if will_retry
      Rails.logger.warn("LoopsDispatchWorker: Scheduled self-service envelope #{envelope.id} for retry (attempt #{envelope.attempt_count}/#{LoopsOutboxEnvelope::MAX_ATTEMPTS}, next at #{envelope.next_attempt_at&.iso8601})")
    else
      Rails.logger.warn("LoopsDispatchWorker: Permanently failed self-service envelope #{envelope.id} for #{email_normalized} after attempt #{envelope.attempt_count}")
    end
  end

  def record_envelopes_failure(envelopes, email_normalized:, error:, stage:, loops_payload_sent: nil, response: nil)
    now = Time.current
    retrying = 0
    failed = 0

    ApplicationRecord.transaction do
      envelopes.each do |envelope|
        begin
          will_retry = envelope.record_failure!(
            error: error,
            stage: stage,
            loops_payload_sent: loops_payload_sent,
            response: response,
            now: now
          )
          will_retry ? retrying += 1 : failed += 1
        rescue ActiveRecord::RecordNotFound
          next
        end
      end
    end

    if retrying > 0
      Rails.logger.warn("LoopsDispatchWorker: Scheduled #{retrying} envelope(s) for #{email_normalized} for retry (stage=#{stage})")
    end
    if failed > 0
      Rails.logger.warn("LoopsDispatchWorker: Permanently failed #{failed} envelope(s) for #{email_normalized} (stage=#{stage}): #{error.message}")
    end
  end

  # Merge multiple envelopes: combine payloads, latest modified_at wins per field
  def merge_envelopes(envelopes)
    merged = {}

    envelopes.each do |envelope|
      envelope.payload.each do |field_name, field_data|
        existing = merged[field_name]

        if existing.nil?
          merged[field_name] = field_data.dup
        else
          # Compare modified_at timestamps - keep latest
          # Handle both string and symbol keys (JSONB from DB has string keys)
          existing_hash = existing.is_a?(Hash) ? existing : {}
          field_data_hash = field_data.is_a?(Hash) ? field_data : {}

          existing_modified_at = existing_hash[:modified_at] || existing_hash["modified_at"]
          new_modified_at = field_data_hash[:modified_at] || field_data_hash["modified_at"]

          existing_time = Time.parse(existing_modified_at.to_s) rescue Time.at(0)
          new_time = Time.parse(new_modified_at.to_s) rescue Time.at(0)

          if new_time > existing_time
            merged[field_name] = field_data.dup
          end
        end
      end
    end

    merged
  end

  # Filter by loops_field_baselines: drop fields whose value equals baseline and hasn't expired
  # For :override strategy fields, always include (even if value matches baseline)
  def filter_by_baselines(email_normalized, merged_payload)
    filtered = {}

    merged_payload.each do |field_name, field_data|
      # Skip mailingLists - it's handled separately via LoopsListSubscription table
      if field_name == "mailingLists" || field_name == :mailingLists
        filtered[field_name] = field_data
        next
      end

      # Handle both string and symbol keys
      field_data_hash = field_data.is_a?(Hash) ? field_data : {}
      current_value = field_data_hash[:value] || field_data_hash["value"]
      strategy = (field_data_hash[:strategy] || field_data_hash["strategy"])&.to_sym || :upsert

      # For override strategy, always include (even if value matches baseline)
      # This allows override fields to explicitly set null values
      if strategy == :override
        filtered[field_name] = field_data
        next
      end

      baseline = LoopsFieldBaseline.find_by(
        email_normalized: email_normalized,
        field_name: field_name
      )

      if baseline.nil?
        # No baseline - include field
        filtered[field_name] = field_data
      elsif baseline.expires_at && baseline.expires_at < Time.current
        # Baseline expired - include field
        filtered[field_name] = field_data
      elsif baseline.last_sent_value.to_json != current_value.to_json
        # Value changed - include field
        filtered[field_name] = field_data
      else
        # Value unchanged and not expired - skip field
        Rails.logger.debug("LoopsDispatchWorker: Skipping #{field_name} for #{email_normalized} - unchanged")
      end
    end

    filtered
  end

  # Apply strategies: :upsert (only update if value is not nil), :override (always update)
  def apply_strategies(filtered_payload)
    result = {}

    filtered_payload.each do |field_name, field_data|
      # Handle both string and symbol keys
      field_data_hash = field_data.is_a?(Hash) ? field_data : {}
      strategy = (field_data_hash[:strategy] || field_data_hash["strategy"])&.to_sym || :upsert
      value = field_data_hash[:value] || field_data_hash["value"]

      case strategy
      when :upsert
        # Only include if value is not nil
        if value != nil
          result[field_name] = value
        end
      when :override
        # Always include (even if nil)
        result[field_name] = value
      else
        # Unknown strategy - default to upsert behavior
        if value != nil
          result[field_name] = value
        end
      end
    end

    result
  end

  # Process mailing lists: idempotence check, default list injection, catalog sync, validation
  def process_mailing_lists(merged_payload, email_normalized, sync_source, contact_exists, envelopes)
    # Extract list IDs from payload
    list_ids = extract_mailing_lists_list_ids(merged_payload)

    # Step 2: Add default list for new contacts if needed
    if sync_source && !contact_exists
      list_ids = add_default_list_if_needed(email_normalized, list_ids)

      # Also inject other initial fields (userGroup, source)
      inject_initial_fields_for_new_contact(merged_payload, sync_source, email_normalized)
    end

    # Return early if no lists to process
    if list_ids.empty?
      update_mailing_lists_payload(merged_payload, [])
      return
    end

    # Step 1: Idempotence check - filter out already-subscribed lists
    list_ids = filter_idempotent_lists(email_normalized, list_ids)

    # Return early if all lists were already subscribed
    if list_ids.empty?
      update_mailing_lists_payload(merged_payload, [])
      return
    end

    # Step 3: Ensure catalog knows about the list IDs we need to validate
    ensure_catalog_has_lists(list_ids)

    # Step 4: Validate list IDs against catalog
    validation_result = validate_list_ids(list_ids)

    # Store validation warnings in envelopes if invalid IDs found
    if validation_result[:invalid_list_ids].any?
      store_validation_warnings(envelopes, validation_result[:invalid_list_ids], sync_source, contact_exists)
    end

    # Update payload with validated list IDs
    update_mailing_lists_payload(merged_payload, validation_result[:valid_list_ids])
  end

  # Extract mailing list IDs from payload (handles string/symbol keys)
  def extract_mailing_lists_list_ids(payload)
    data = payload["mailingLists"] || payload[:mailingLists]
    return [] unless data.is_a?(Hash)

    value = data[:value] || data["value"] || {}
    return [] unless value.is_a?(Hash)

    value.select { |_id, subscribed| subscribed == true }.keys
  end

  # Filter out already-subscribed lists (idempotence check)
  def filter_idempotent_lists(email_normalized, list_ids)
    return [] if list_ids.empty?

    already_subscribed = LoopsListSubscription.where(
      email_normalized: email_normalized,
      list_id: list_ids
    ).pluck(:list_id).to_set

    (list_ids.to_set - already_subscribed).to_a
  end

  # Add default list for new contacts if not already subscribed
  def add_default_list_if_needed(email_normalized, list_ids)
    default_id = ENV["DEFAULT_LOOPS_LIST_ID"].presence
    return list_ids unless default_id

    # Skip if already in list or already subscribed
    return list_ids if list_ids.include?(default_id)
    return list_ids if LoopsListSubscription.exists?(
      email_normalized: email_normalized,
      list_id: default_id
    )

    list_ids + [ default_id ]
  end

  # Inject initial fields (userGroup, source) for new contacts
  def inject_initial_fields_for_new_contact(merged_payload, sync_source, email_normalized)
    initial_fields = LoopsFieldBaseline.initial_payload_for_new_contact(sync_source)
    initial_fields.each do |field_name, field_data|
      # Skip mailingLists - we handle it separately above
      next if field_name == "mailingLists" || field_name == :mailingLists

      # Only add if not already present (queued envelopes take precedence)
      merged_payload[field_name] ||= field_data
    end
  end

  # Ensure the LoopsList catalog knows about specific list IDs before validation.
  # Previously this only synced when the catalog was completely empty, which meant
  # newly-created lists could silently fail validation for thousands of contacts
  # before the SyncLoopsListsWorker (default queue) got a thread.
  def ensure_catalog_has_lists(list_ids)
    return if list_ids.empty?
    return if LoopsList.where(loops_list_id: list_ids).count == list_ids.size

    Rails.logger.info("LoopsDispatchWorker: Catalog missing list IDs #{list_ids - LoopsList.where(loops_list_id: list_ids).pluck(:loops_list_id)}, syncing")

    lock_id = 0x4C4C5353  # ASCII: "LLSS" (Loops List Sync)

    ActiveRecord::Base.connection_pool.with_connection do |connection|
      result = connection.execute("SELECT pg_try_advisory_lock(#{lock_id})")
      lock_acquired = result.first["pg_try_advisory_lock"]

      if lock_acquired
        begin
          if LoopsList.where(loops_list_id: list_ids).count < list_ids.size
            SyncLoopsListsWorker.new.perform
          end
        ensure
          connection.execute("SELECT pg_advisory_unlock(#{lock_id})")
        end
      else
        sleep(0.5)
      end
    end
  end

  # Validate list IDs against catalog
  def validate_list_ids(list_ids)
    return { valid_list_ids: [], invalid_list_ids: [] } if list_ids.empty?

    known_list_ids = LoopsList.where(loops_list_id: list_ids)
                              .pluck(:loops_list_id)
                              .to_set

    valid_list_ids = (list_ids.to_set & known_list_ids).to_a
    invalid_list_ids = (list_ids.to_set - known_list_ids).to_a

    { valid_list_ids: valid_list_ids, invalid_list_ids: invalid_list_ids }
  end

  # Update payload with validated list IDs (or remove if empty)
  def update_mailing_lists_payload(payload, valid_list_ids)
    if valid_list_ids.empty?
      payload.delete("mailingLists")
      payload.delete(:mailingLists)
    else
      payload["mailingLists"] = {
        value: valid_list_ids.index_with { true },
        strategy: :override,
        modified_at: Time.current.iso8601
      }
    end
  end

  # Store validation warnings in envelopes
  def store_validation_warnings(envelopes, invalid_list_ids, sync_source, contact_exists)
    envelopes.each do |envelope|
      # Only update if this envelope contains mailingLists OR if we added default list
      has_mailing_lists = envelope.payload.key?("mailingLists") || envelope.payload.key?(:mailingLists)
      is_default_list_case = sync_source && !contact_exists && invalid_list_ids.include?(ENV["DEFAULT_LOOPS_LIST_ID"].presence)
      next unless has_mailing_lists || is_default_list_case

      # Merge validation warnings with existing error content
      existing_error = envelope.error || {}
      existing_error = existing_error.dup if existing_error.is_a?(Hash)
      existing_error["validation_warnings"] = {
        invalid_list_ids: invalid_list_ids,
        message: "Some mailing list IDs were not found in Loops catalog",
        occurred_at: Time.current.iso8601
      }

      envelope.update_columns(
        error: existing_error,
        updated_at: Time.current
      )
    end
  end

  # Snapshot pre-send baseline/change state for a sync-source batch so a crash
  # after Loops confirms can be recovered into audits without losing former values.
  def build_sync_sending_context(email_normalized, envelopes, filtered_payload, loops_payload)
    provenance = envelopes.first&.provenance || {}
    changes = []
    sent_fields = []
    filtered_fields = []

    filtered_payload.each do |field_name, field_data|
      next if field_name == "mailingLists" || field_name == :mailingLists

      if loops_payload.key?(field_name)
        sent_fields << field_name.to_s
        baseline = LoopsFieldBaseline.find_by(email_normalized: email_normalized, field_name: field_name)
        field_data_hash = field_data.is_a?(Hash) ? field_data : {}
        field_provenance = provenance["fields"]&.find { |f|
          sync_source_field_name = f["sync_source_field_name"]
          sync_source_field_name&.sub(/\ALoops\s*-\s*/i, "") == field_name ||
          field_name == sync_source_field_name
        }

        changes << {
          "field_name" => field_name.to_s,
          "former" => baseline&.last_sent_value,
          "new" => loops_payload[field_name],
          "strategy" => (field_data_hash[:strategy] || field_data_hash["strategy"] || :upsert).to_s,
          "field_provenance" => field_provenance
        }
      else
        filtered_fields << field_name.to_s
      end
    end

    mailing_list_changes = []
    if loops_payload.key?("mailingLists") && loops_payload["mailingLists"].is_a?(Hash)
      sent_fields << "mailingLists"
      loops_payload["mailingLists"].each do |list_id, subscribed|
        next unless subscribed == true
        field_provenance = provenance["fields"]&.find { |f|
          f["derived_to_loops_field"] == "mailingLists" &&
          (f["mailing_list_ids"] || []).include?(list_id)
        }
        mailing_list_changes << {
          "list_id" => list_id,
          "field_provenance" => field_provenance
        }
      end
    end

    {
      "self_service" => false,
      "batch_envelope_ids" => envelopes.map(&:id),
      "loops_payload" => loops_payload,
      "sent_fields" => sent_fields,
      "filtered_fields" => filtered_fields,
      "changes" => changes,
      "mailing_list_changes" => mailing_list_changes
    }
  end

  def recover_sending_envelopes!(email_normalized, sending_envelopes, summary)
    self_service_sending, sync_sending = sending_envelopes.partition(&:self_service?)

    self_service_sending.each do |envelope|
      outcome = recover_sending_group(email_normalized, [ envelope ])
      if outcome == :error
        summary[:errors] += 1
      else
        summary[outcome] += 1
      end
    end

    sync_sending.group_by { |env| env.sending_context&.dig("batch_envelope_ids") || [ env.id ] }.each_value do |group|
      outcome = recover_sending_group(email_normalized, group)
      if outcome == :error
        summary[:errors] += group.size
      else
        summary[outcome] += group.size
      end
    end
  end

  def recover_sending_group(email_normalized, group_envelopes)
    primary = group_envelopes.first
    ctx = primary.sending_context

    if !ctx.is_a?(Hash) || ctx["loops_payload"].blank?
      requeue_sending_group!(group_envelopes)
      Rails.logger.warn("LoopsDispatchWorker: Requeued #{group_envelopes.size} stale sending envelope(s) for #{email_normalized} (missing sending_context)")
      return :requeued
    end

    contact = LoopsService.find_contact(email: email_normalized).first
    if loops_contact_matches_payload?(contact, ctx["loops_payload"])
      if ctx["self_service"] == true
        recover_self_service_audit!(email_normalized, primary, ctx)
      else
        recover_sync_audits!(email_normalized, group_envelopes, ctx)
      end
      Rails.logger.info("LoopsDispatchWorker: Recovered missing audit(s) for #{group_envelopes.size} stale sending envelope(s) for #{email_normalized}")
      :recovered
    else
      requeue_sending_group!(group_envelopes)
      Rails.logger.warn("LoopsDispatchWorker: Requeued #{group_envelopes.size} stale sending envelope(s) for #{email_normalized} (Loops state did not reflect payload)")
      :requeued
    end
  rescue => e
    Rails.logger.error("LoopsDispatchWorker: Error recovering stale sending envelope(s) for #{email_normalized}: #{e.class} - #{e.message}")
    :error
  end

  def requeue_sending_group!(group_envelopes)
    now = Time.current
    LoopsOutboxEnvelope.where(id: group_envelopes.map(&:id)).update_all(
      status: "queued",
      next_attempt_at: nil,
      sending_started_at: nil,
      sending_context: nil,
      updated_at: now
    )
  end

  def recover_self_service_audit!(email_normalized, envelope, ctx)
    request_id = "recovered-#{envelope.id}-#{SecureRandom.hex(4)}"
    loops_payload = ctx["loops_payload"] || {}

    ApplicationRecord.transaction do
      now = Time.current
      Array(ctx["changes"]).each do |change|
        field_name = change["field_name"]
        list_id = change["list_id"]
        list = list_id ? LoopsList.find_by(loops_list_id: list_id) : nil

        if list_id
          begin
            LoopsListSubscription.find_or_create_by!(email_normalized: email_normalized, list_id: list_id)
          rescue ActiveRecord::RecordNotUnique
            # Already exists
          end
        else
          LoopsFieldBaseline.find_or_create_baseline(email_normalized: email_normalized, field_name: field_name)
                            .update_sent_value(value: change["new"], expires_in_days: 90)
        end

        audit_provenance = (envelope.provenance || {}).except("fields").merge(
          "outbox_envelope_id" => envelope.id,
          "recovered_from_sending" => true,
          "loops_payload_sent" => loops_payload
        )
        if list_id
          audit_provenance["list"] = {
            "id" => list_id,
            "name" => list&.name,
            "is_public" => list&.is_public
          }
        end

        LoopsContactChangeAudit.create!(
          occurred_at: now,
          email_normalized: email_normalized,
          field_name: field_name,
          former_loops_value: change["former"],
          new_loops_value: change["new"],
          strategy: change["strategy"],
          sync_source_id: nil,
          is_self_service: true,
          provenance: audit_provenance,
          request_id: request_id
        )
      end

      envelope.update!(
        status: envelope.error&.dig("validation_warnings").present? ? :partially_sent : :sent,
        next_attempt_at: nil,
        sending_started_at: nil,
        sending_context: nil
      )
    end
  end

  def recover_sync_audits!(email_normalized, group_envelopes, ctx)
    primary = group_envelopes.first
    provenance = primary.provenance || {}
    request_id = "recovered-#{primary.id}-#{SecureRandom.hex(4)}"
    loops_payload = ctx["loops_payload"] || {}
    sent_fields = Set.new(Array(ctx["sent_fields"]))
    filtered_fields = Set.new(Array(ctx["filtered_fields"]))

    ApplicationRecord.transaction do
      now = Time.current

      Array(ctx["changes"]).each do |change|
        field_name = change["field_name"]
        field_provenance = change["field_provenance"]

        LoopsFieldBaseline.find_or_create_baseline(email_normalized: email_normalized, field_name: field_name)
                          .update_sent_value(value: change["new"], expires_in_days: 90)

        audit_provenance = {
          "sync_source_type" => provenance["sync_source_type"],
          "recovered_from_sending" => true,
          "outbox_envelope_id" => primary.id,
          "loops_payload_sent" => loops_payload
        }
        audit_provenance["sync_source_metadata"] = provenance["sync_source_metadata"] if provenance["sync_source_metadata"]

        LoopsContactChangeAudit.create!(
          occurred_at: now,
          email_normalized: email_normalized,
          field_name: field_name,
          former_loops_value: change["former"],
          new_loops_value: change["new"],
          former_sync_source_value: field_provenance&.dig("former_sync_source_value"),
          new_sync_source_value: field_provenance&.dig("new_sync_source_value"),
          strategy: change["strategy"],
          sync_source_id: provenance["sync_source_id"],
          sync_source_table_id: provenance["sync_source_table_id"],
          sync_source_record_id: provenance["sync_source_record_id"],
          sync_source_field_id: field_provenance&.dig("sync_source_field_id"),
          provenance: audit_provenance,
          request_id: request_id
        )
      end

      Array(ctx["mailing_list_changes"]).each do |ml_change|
        list_id = ml_change["list_id"]
        field_provenance = ml_change["field_provenance"]

        begin
          LoopsListSubscription.find_or_create_by!(email_normalized: email_normalized, list_id: list_id)
        rescue ActiveRecord::RecordNotUnique
          # Already exists
        end

        loops_list = LoopsList.find_by(loops_list_id: list_id)
        audit_provenance = {
          "sync_source_type" => provenance["sync_source_type"],
          "recovered_from_sending" => true,
          "outbox_envelope_id" => primary.id,
          "list" => {
            "id" => list_id,
            "name" => loops_list&.name,
            "is_public" => loops_list&.is_public
          },
          "loops_payload_sent" => { "mailingLists" => { list_id => true } }
        }
        audit_provenance["sync_source_metadata"] = provenance["sync_source_metadata"] if provenance["sync_source_metadata"]

        LoopsContactChangeAudit.create!(
          occurred_at: now,
          email_normalized: email_normalized,
          field_name: "mailingList:#{list_id}",
          former_loops_value: false,
          new_loops_value: true,
          former_sync_source_value: field_provenance&.dig("former_sync_source_value"),
          new_sync_source_value: field_provenance&.dig("new_sync_source_value"),
          strategy: "subscribe",
          sync_source_id: provenance["sync_source_id"],
          sync_source_table_id: provenance["sync_source_table_id"],
          sync_source_record_id: provenance["sync_source_record_id"],
          sync_source_field_id: field_provenance&.dig("sync_source_field_id"),
          provenance: audit_provenance,
          request_id: request_id
        )
      end

      group_envelopes.each do |envelope|
        envelope_fields = Set.new(envelope.payload.keys)
        envelope_sent_fields = envelope_fields & sent_fields
        envelope_filtered_fields = envelope_fields & filtered_fields
        has_validation_warnings = envelope.error.present? &&
                                 envelope.error.is_a?(Hash) &&
                                 envelope.error["validation_warnings"].present?

        final_status =
          if envelope_sent_fields.any? && envelope_filtered_fields.empty? && !has_validation_warnings
            :sent
          elsif envelope_sent_fields.any? || has_validation_warnings
            :partially_sent
          else
            :ignored_noop
          end

        envelope.update!(
          status: final_status,
          next_attempt_at: nil,
          sending_started_at: nil,
          sending_context: nil
        )
      end
    end
  end

  def loops_contact_matches_payload?(contact, loops_payload)
    return false unless contact.is_a?(Hash) && loops_payload.is_a?(Hash) && loops_payload.any?

    loops_payload.all? do |field_name, expected|
      key = field_name.to_s
      if key == "mailingLists" && expected.is_a?(Hash)
        actual_lists = contact["mailingLists"]
        next false unless actual_lists.is_a?(Hash)
        expected.all? { |list_id, wanted| (actual_lists[list_id] == true) == (wanted == true) }
      elsif key == "subscribed"
        (contact["subscribed"] != false) == (expected == true)
      else
        values_match?(contact[key], expected)
      end
    end
  end

  def values_match?(actual, expected)
    if actual.is_a?(Array) || expected.is_a?(Array) || actual.is_a?(Hash) || expected.is_a?(Hash)
      actual == expected
    else
      (actual || "").to_s.strip == (expected || "").to_s.strip
    end
  end
end
