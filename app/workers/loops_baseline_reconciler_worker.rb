require_relative "../lib/email_normalizer"

# Rolling reconciler that periodically checks the oldest-N contacts in
# LoopsFieldBaseline against live Loops (prioritizing subscribed=true contacts
# first) and refreshes drifted local baselines.
#
# Safety properties:
# - Bounded per run (DEFAULT_BATCH_SIZE = 25) and skips contacts checked within
#   DEFAULT_MIN_INTERVAL_HOURS (24h).
# - All Loops API reads go through LoopsService.find_contact (shared global
#   Redis rate limiter + 429 metrics) and stop early on RateLimitError.
# - Acquires per-email LoopsWriteLock and skips emails with queued or sending
#   outbox envelopes so it never races with LoopsDispatchWorker.
# - Respects PrepareLoopsFieldsForOutboxJob::RESERVED_LOOPS_FIELDS for writable
#   properties while keeping the local `subscribed` baseline fresh for
#   prioritization. Never writes to Loops.
class LoopsBaselineReconcilerWorker
  include Sidekiq::Worker

  sidekiq_options queue: :default, retry: false

  # Singleton advisory lock so overlapping scheduled runs do not duplicate work
  SINGLETON_LOCK_ID = 0x4C425257 # ASCII: "LBRW" (LoopsBaselineReconcilerWorker)

  DEFAULT_BATCH_SIZE = 25
  DEFAULT_MIN_INTERVAL_HOURS = 24
  BASELINE_TTL_DAYS = 90

  def perform(batch_size = nil, min_interval_hours = nil)
    limit = (batch_size || ENV.fetch("BASELINE_RECONCILER_BATCH_SIZE", DEFAULT_BATCH_SIZE)).to_i
    interval_hours = (min_interval_hours || ENV.fetch("BASELINE_RECONCILER_MIN_INTERVAL_HOURS", DEFAULT_MIN_INTERVAL_HOURS)).to_f
    return empty_summary if limit <= 0

    with_singleton_lock do
      reconcile_batch(limit: limit, min_interval: interval_hours.hours)
    end || empty_summary
  end

  # Selects up to `limit` distinct normalized emails ordered by:
  # 1. subscribed=true first (0), unknown subscription state next (1), subscribed=false last (2)
  # 2. oldest last_reconciled_at first (NULLS FIRST)
  # 3. email_normalized ASC for deterministic tie-breaking
  # Excludes contacts reconciled within `min_interval` and contacts with queued or sending outbox envelopes.
  def select_candidates(limit:, min_interval:, now: Time.current)
    cutoff = now - min_interval

    sql = <<~SQL.squish
      SELECT b.email_normalized
      FROM loops_field_baselines b
      WHERE NOT EXISTS (
        SELECT 1 FROM loops_outbox_envelopes e
        WHERE e.email_normalized = b.email_normalized
          AND e.status IN ('queued', 'sending')
      )
      GROUP BY b.email_normalized
      HAVING MAX(b.last_reconciled_at) IS NULL OR MAX(b.last_reconciled_at) <= :cutoff
      ORDER BY
        CASE
          WHEN BOOL_OR(b.field_name = 'subscribed' AND b.last_sent_value = 'true'::jsonb) THEN 0
          WHEN BOOL_OR(b.field_name = 'subscribed' AND b.last_sent_value = 'false'::jsonb) THEN 2
          ELSE 1
        END ASC,
        MAX(b.last_reconciled_at) ASC NULLS FIRST,
        b.email_normalized ASC
      LIMIT :limit
    SQL

    sanitized = ActiveRecord::Base.sanitize_sql_array([ sql, { cutoff: cutoff, limit: limit } ])
    ActiveRecord::Base.connection.select_values(sanitized)
  end

  private

  def empty_summary
    { checked: 0, drifted_contacts: 0, drifted_fields: 0, missing_contacts: 0, skipped_locked: 0, skipped_queued: 0, errors: 0, rate_limited: false }
  end

  def with_singleton_lock
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      result = connection.execute("SELECT pg_try_advisory_lock(#{SINGLETON_LOCK_ID})")
      acquired = ActiveModel::Type::Boolean.new.cast(result.first["pg_try_advisory_lock"]) == true
      unless acquired
        Rails.logger.debug("LoopsBaselineReconcilerWorker: Skipping - another run is already active")
        return nil
      end

      begin
        yield
      ensure
        connection.execute("SELECT pg_advisory_unlock(#{SINGLETON_LOCK_ID})")
      end
    end
  end

  def reconcile_batch(limit:, min_interval:)
    summary = empty_summary
    candidates = select_candidates(limit: limit, min_interval: min_interval)
    return summary if candidates.empty?

    candidates.each do |email_normalized|
      begin
        reconcile_contact(email_normalized, summary)
      rescue LoopsService::RateLimitError => e
        summary[:rate_limited] = true
        Rails.logger.warn("LoopsBaselineReconcilerWorker: Rate limited by Loops API, stopping batch early after #{summary[:checked]} contacts: #{e.message}")
        break
      rescue => e
        summary[:errors] += 1
        Rails.logger.warn("LoopsBaselineReconcilerWorker: Error reconciling contact: #{e.class} - #{e.message}")
      end
    end

    Rails.logger.info(
      "LoopsBaselineReconcilerWorker: Finished batch " \
      "(checked=#{summary[:checked]}, drifted_contacts=#{summary[:drifted_contacts]}, " \
      "drifted_fields=#{summary[:drifted_fields]}, missing_contacts=#{summary[:missing_contacts]}, " \
      "skipped_locked=#{summary[:skipped_locked]}, skipped_queued=#{summary[:skipped_queued]}, " \
      "errors=#{summary[:errors]}, rate_limited=#{summary[:rate_limited]})"
    )

    summary
  end

  def reconcile_contact(email_normalized, summary)
    acquired = LoopsWriteLock.try_with_lock(email_normalized) do
      if LoopsOutboxEnvelope.where(status: [ :queued, :sending ]).for_email(email_normalized).exists?
        summary[:skipped_queued] += 1
        next
      end

      now = Time.current
      contacts = LoopsService.find_contact(email: email_normalized)
      contact = contacts.is_a?(Array) ? contacts.first : nil

      summary[:checked] += 1

      if contact.nil?
        summary[:missing_contacts] += 1
        LoopsFieldBaseline.where(email_normalized: email_normalized).update_all(
          last_reconciled_at: now,
          updated_at: now
        )
        next
      end

      drifted_fields = sync_contact_baselines!(email_normalized, contact, now)
      if drifted_fields > 0
        summary[:drifted_contacts] += 1
        summary[:drifted_fields] += drifted_fields
      end
    end

    summary[:skipped_locked] += 1 unless acquired
  end

  def sync_contact_baselines!(email_normalized, contact_hash, now)
    drifted_count = 0
    existing_by_field = LoopsFieldBaseline.where(email_normalized: email_normalized).index_by(&:field_name)

    ApplicationRecord.transaction do
      # 1. Keep `subscribed` baseline current so prioritization knows subscribed=true vs false
      if contact_hash.key?("subscribed")
        live_subscribed = contact_hash["subscribed"] != false
        drifted_count += upsert_baseline!(existing_by_field["subscribed"], email_normalized, "subscribed", live_subscribed, now)
      end

      # 2. Reconcile non-system, non-reserved writable fields present in live Loops
      live_writable_fields = Set.new
      contact_hash.each do |field_name, live_value|
        next if LoopsFieldBaseline::SYSTEM_FIELDS.include?(field_name)
        next if PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(field_name)

        live_writable_fields << field_name
        existing = existing_by_field[field_name]
        next if existing.nil? && live_value.nil?

        drifted_count += upsert_baseline!(existing, email_normalized, field_name, live_value, now)
      end

      # 3. Clear local non-reserved baselines for fields that are now absent/nil in live Loops
      existing_by_field.each do |field_name, baseline|
        next if field_name == "subscribed"
        next if LoopsFieldBaseline::SYSTEM_FIELDS.include?(field_name)
        next if PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(field_name)
        next if live_writable_fields.include?(field_name)
        next if baseline.last_sent_value.nil?

        drifted_count += upsert_baseline!(baseline, email_normalized, field_name, nil, now)
      end

      # 4. Seed any missing mailing list subscriptions from live Loops
      LoopsFieldBaseline.seed_list_subscriptions_from_loops_response!(email_normalized, contact_hash)

      # 5. Stamp last_reconciled_at on all baselines for this contact
      LoopsFieldBaseline.where(email_normalized: email_normalized).update_all(
        last_reconciled_at: now,
        updated_at: now
      )
    end

    drifted_count
  end

  def upsert_baseline!(existing, email_normalized, field_name, live_value, now)
    if existing.nil?
      LoopsFieldBaseline.create!(
        email_normalized: email_normalized,
        field_name: field_name,
        last_sent_value: live_value,
        last_sent_at: now,
        expires_at: now + BASELINE_TTL_DAYS.days,
        last_reconciled_at: now
      )
      1
    elsif existing.last_sent_value.to_json != live_value.to_json
      existing.update!(
        last_sent_value: live_value,
        last_sent_at: now,
        expires_at: now + BASELINE_TTL_DAYS.days,
        last_reconciled_at: now
      )
      1
    else
      0
    end
  end
end
