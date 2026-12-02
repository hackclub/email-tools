require_relative "../lib/email_normalizer"

# Rolling reconciler that periodically checks LoopsFieldBaseline contacts
# against live Loops and refreshes drifted local baselines.
#
# Scheduling (see select_candidates):
# - Every contact belongs to one priority class: subscribed=true,
#   unknown subscription state, or subscribed=false.
# - Each run gives every class a small quota of slots, so every class advances
#   last_reconciled_at on every run and subscribed contacts stay fresh.
# - All remaining slots (the "oldest lane") go to the contacts that have gone
#   longest without a check, across all classes. This lane alone bounds how stale
#   any baseline can get: with the defaults (50 per run every 5 minutes, 28
#   oldest-lane slots) it covers 8,064 contacts per day, so a population of up to
#   about 241k contacts is fully reconciled within RECONCILE_WINDOW_DAYS (30 d).
#   See .window_report for the live bound.
#
# Safety properties:
# - Bounded per run (DEFAULT_BATCH_SIZE) and skips contacts checked within
#   DEFAULT_MIN_INTERVAL_HOURS (24h).
# - All Loops API reads go through LoopsService.find_contact (shared global
#   Redis rate limiter + 429 metrics) and stop early on RateLimitError.
# - Acquires per-email LoopsWriteLock and skips emails with queued or sending
#   outbox envelopes so it never races with LoopsDispatchWorker.
# - Respects PrepareLoopsFieldsForOutboxJob::RESERVED_LOOPS_FIELDS for writable
#   properties while keeping the local `subscribed` baseline fresh for
#   prioritization. Records every list Loops reports (true or false) so the sync
#   never re-adds a list the contact left. Never writes to Loops.
class LoopsBaselineReconcilerWorker
  include Sidekiq::Worker

  sidekiq_options queue: :default, retry: false

  # Singleton advisory lock so overlapping scheduled runs do not duplicate work
  SINGLETON_LOCK_ID = 0x4C425257 # ASCII: "LBRW" (LoopsBaselineReconcilerWorker)

  DEFAULT_BATCH_SIZE = 50
  DEFAULT_MIN_INTERVAL_HOURS = 24
  BASELINE_TTL_DAYS = 90

  # Must match the `every` interval of loops_baseline_reconciler in config/sidekiq.yml
  SCHEDULE_INTERVAL_MINUTES = 5
  # Every baseline should be reconciled at least this often
  RECONCILE_WINDOW_DAYS = 30

  # Priority class ids, as computed in SQL by select_candidates
  PRIORITY_CLASSES = { subscribed: 0, unknown: 1, unsubscribed: 2 }.freeze

  # Share of each batch reserved per class (at least 1 slot each once the batch
  # has room for every class). Unused class slots fall through to the oldest lane.
  CLASS_QUOTA_SHARES = { subscribed: 0.3, unknown: 0.1, unsubscribed: 0.04 }.freeze

  def perform(batch_size = nil, min_interval_hours = nil)
    limit = (batch_size || ENV.fetch("BASELINE_RECONCILER_BATCH_SIZE", DEFAULT_BATCH_SIZE)).to_i
    interval_hours = (min_interval_hours || ENV.fetch("BASELINE_RECONCILER_MIN_INTERVAL_HOURS", DEFAULT_MIN_INTERVAL_HOURS)).to_f
    return empty_summary if limit <= 0

    with_singleton_lock do
      reconcile_batch(limit: limit, min_interval: interval_hours.hours)
    end || empty_summary
  end

  # Slots per priority class for a batch of `limit`.
  def self.class_quotas(limit)
    return PRIORITY_CLASSES.keys.index_with { 0 } if limit < PRIORITY_CLASSES.size

    CLASS_QUOTA_SHARES.transform_values { |share| [ (limit * share).floor, 1 ].max }
  end

  # Slots per batch that always go to the globally oldest contacts.
  def self.oldest_lane_size(limit)
    limit - class_quotas(limit).values.sum
  end

  # Days for the oldest lane alone to cycle through `contact_count` contacts.
  def self.full_cycle_days(contact_count, limit: DEFAULT_BATCH_SIZE)
    per_day = oldest_lane_size(limit) * (24 * 60 / SCHEDULE_INTERVAL_MINUTES)
    return Float::INFINITY if per_day <= 0

    contact_count.to_f / per_day
  end

  # Read-only snapshot for operators: contacts and staleness per class and the
  # projected worst-case reconcile window. Scans loops_field_baselines once.
  def self.window_report(limit: DEFAULT_BATCH_SIZE, now: Time.current)
    rows = ActiveRecord::Base.connection.select_rows(<<~SQL.squish)
      SELECT priority_class, COUNT(*), COUNT(last_reconciled_at),
             MIN(COALESCE(last_reconciled_at, first_seen_at))
      FROM (#{per_contact_sql}) per_contact
      GROUP BY priority_class
    SQL

    by_class = PRIORITY_CLASSES.keys.index_with { { contacts: 0, reconciled: 0, oldest_reference_at: nil } }
    rows.each do |klass, contacts, reconciled, oldest|
      name = PRIORITY_CLASSES.key(klass.to_i)
      by_class[name] = {
        contacts: contacts.to_i,
        reconciled: reconciled.to_i,
        oldest_reference_at: oldest && ActiveRecord::Type::DateTime.new.cast(oldest)
      }
    end

    total = by_class.values.sum { |c| c[:contacts] }
    cycle_days = full_cycle_days(total, limit: limit)
    {
      generated_at: now,
      batch_size: limit,
      class_quotas: class_quotas(limit),
      oldest_lane_size: oldest_lane_size(limit),
      total_contacts: total,
      full_cycle_days: cycle_days.finite? ? cycle_days.round(1) : nil,
      window_days: RECONCILE_WINDOW_DAYS,
      within_window: cycle_days <= RECONCILE_WINDOW_DAYS,
      classes: by_class
    }
  end

  # One row per contact: its priority class, latest reconcile and first baseline time.
  def self.per_contact_sql
    <<~SQL.squish
      SELECT b.email_normalized,
        CASE
          WHEN BOOL_OR(b.field_name = 'subscribed' AND b.last_sent_value = 'true'::jsonb) THEN #{PRIORITY_CLASSES[:subscribed]}
          WHEN BOOL_OR(b.field_name = 'subscribed' AND b.last_sent_value = 'false'::jsonb) THEN #{PRIORITY_CLASSES[:unsubscribed]}
          ELSE #{PRIORITY_CLASSES[:unknown]}
        END AS priority_class,
        MAX(b.last_reconciled_at) AS last_reconciled_at,
        MIN(b.created_at) AS first_seen_at
      FROM loops_field_baselines b
      GROUP BY b.email_normalized
    SQL
  end

  # Selects up to `limit` distinct normalized emails, skipping contacts
  # reconciled within `min_interval` and contacts with queued or sending outbox
  # envelopes. Staleness is measured from last_reconciled_at, or from the first
  # baseline's created_at for never-reconciled contacts (so new contacts queue
  # behind old ones instead of jumping ahead).
  #
  # 1. Class quota slots (see .class_quotas): the stalest contacts of each
  #    priority class (subscribed=true, unknown, subscribed=false).
  # 2. Oldest lane: every remaining slot goes to the stalest contacts overall,
  #    regardless of class. Ties break by class, then email.
  def select_candidates(limit:, min_interval:, now: Time.current)
    select_candidates_with_class(limit: limit, min_interval: min_interval, now: now).map(&:first)
  end

  # Same as select_candidates, returning [email_normalized, priority_class_name] pairs.
  def select_candidates_with_class(limit:, min_interval:, now: Time.current)
    return [] if limit <= 0

    cutoff = now - min_interval
    quotas = self.class.class_quotas(limit)

    sql = <<~SQL.squish
      WITH per_contact AS (
        #{self.class.per_contact_sql}
      ),
      eligible AS (
        SELECT p.email_normalized, p.priority_class,
          COALESCE(p.last_reconciled_at, p.first_seen_at) AS reference_at
        FROM per_contact p
        WHERE (p.last_reconciled_at IS NULL OR p.last_reconciled_at <= :cutoff)
          AND NOT EXISTS (
            SELECT 1 FROM loops_outbox_envelopes e
            WHERE e.email_normalized = p.email_normalized
              AND e.status IN ('queued', 'sending')
          )
      ),
      ranked AS (
        SELECT eligible.*,
          ROW_NUMBER() OVER (
            PARTITION BY priority_class ORDER BY reference_at ASC, email_normalized ASC
          ) AS class_rank
        FROM eligible
      )
      SELECT email_normalized, priority_class
      FROM ranked
      ORDER BY
        CASE
          WHEN priority_class = :subscribed AND class_rank <= :q_subscribed THEN 0
          WHEN priority_class = :unknown AND class_rank <= :q_unknown THEN 0
          WHEN priority_class = :unsubscribed AND class_rank <= :q_unsubscribed THEN 0
          ELSE 1
        END ASC,
        reference_at ASC,
        priority_class ASC,
        email_normalized ASC
      LIMIT :limit
    SQL

    params = PRIORITY_CLASSES.merge(
      cutoff: cutoff,
      limit: limit,
      q_subscribed: quotas[:subscribed],
      q_unknown: quotas[:unknown],
      q_unsubscribed: quotas[:unsubscribed]
    )
    sanitized = ActiveRecord::Base.sanitize_sql_array([ sql, params ])
    ActiveRecord::Base.connection.select_rows(sanitized).map do |email, klass|
      [ email, PRIORITY_CLASSES.key(klass.to_i) ]
    end
  end

  private

  def empty_summary
    {
      checked: 0, drifted_contacts: 0, drifted_fields: 0, missing_contacts: 0, skipped_locked: 0,
      skipped_queued: 0, errors: 0, rate_limited: false,
      checked_by_class: PRIORITY_CLASSES.keys.index_with { 0 }
    }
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
    candidates = select_candidates_with_class(limit: limit, min_interval: min_interval)
    return summary if candidates.empty?

    candidates.each do |email_normalized, priority_class|
      checked_before = summary[:checked]
      begin
        reconcile_contact(email_normalized, summary)
      rescue LoopsService::RateLimitError => e
        summary[:rate_limited] = true
        Rails.logger.warn("LoopsBaselineReconcilerWorker: Rate limited by Loops API, stopping batch early after #{summary[:checked]} contacts: #{e.message}")
        break
      rescue => e
        summary[:errors] += 1
        Rails.logger.warn("LoopsBaselineReconcilerWorker: Error reconciling contact: #{e.class} - #{e.message}")
      ensure
        summary[:checked_by_class][priority_class] += 1 if summary[:checked] > checked_before
      end
    end

    Rails.logger.info(
      "LoopsBaselineReconcilerWorker: Finished batch " \
      "(checked=#{summary[:checked]}, drifted_contacts=#{summary[:drifted_contacts]}, " \
      "drifted_fields=#{summary[:drifted_fields]}, missing_contacts=#{summary[:missing_contacts]}, " \
      "skipped_locked=#{summary[:skipped_locked]}, skipped_queued=#{summary[:skipped_queued]}, " \
      "errors=#{summary[:errors]}, rate_limited=#{summary[:rate_limited]}, " \
      "checked_by_class=#{summary[:checked_by_class].map { |k, v| "#{k}:#{v}" }.join(",")})"
    )

    summary
  end

  def reconcile_contact(email_normalized, summary)
    acquired = LoopsWriteLock.try_with_lock(email_normalized) do
      if LoopsOutboxEnvelope.in_flight.for_email(email_normalized).exists?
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

      # 4. Record every mailing list live Loops reports (joined or left)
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
