class LoopsFieldBaseline < ApplicationRecord
  validates :email_normalized, :field_name, presence: true
  validates :email_normalized, uniqueness: { scope: :field_name }

  scope :expired, -> { where("expires_at < ?", Time.current) }

  # Fields to skip when seeding from Loops response (system fields, not writable properties)
  SYSTEM_FIELDS = %w[id email userId createdAt updatedAt unsubscribedAt listMemberships mailingLists].freeze

  # Find or create a baseline for a given email and field
  def self.find_or_create_baseline(email_normalized:, field_name:)
    find_or_initialize_by(
      email_normalized: email_normalized,
      field_name: field_name
    )
  end

  # Update baseline with new sent value
  def update_sent_value(value:, expires_in_days: 90)
    self.last_sent_value = value
    self.last_sent_at = Time.current
    self.expires_at = Time.current + expires_in_days.days
    save!
  end

  # Check if contact exists in Loops and load baselines if needed
  # Returns true if contact exists (or we already have baselines), false if new contact
  # Side effect: If contact exists but we don't have baselines, loads them automatically
  def self.check_contact_existence_and_load_baselines(email_normalized:)
    # First check if we already have baselines for this email
    if where(email_normalized: email_normalized).exists?
      return true
    end

    # No baselines - check Loops API to see if contact exists
    contacts = LoopsService.find_contact(email: email_normalized)

    # Empty array means contact doesn't exist in Loops
    if contacts.empty?
      return false
    end

    # Contact exists - take the first one (find_contact returns array)
    contact_hash = contacts.first

    # Seed baselines from the contact's current properties
    seed_from_loops_response!(email_normalized, contact_hash)

    # Also seed list subscriptions if they exist
    seed_list_subscriptions_from_loops_response!(email_normalized, contact_hash)

    true
  end

  # Seed all writable properties from Loops response into LoopsFieldBaseline
  # Skip system fields like id, email, userId, timestamps, etc.
  def self.seed_from_loops_response!(email_normalized, contact_hash)
    seeded_count = 0

    contact_hash.each do |field_name, field_value|
      # Skip system fields
      next if SYSTEM_FIELDS.include?(field_name)

      # Skip nil values (they'll be set when we actually send data)
      next if field_value.nil?

      # Create or update baseline for this field
      baseline = find_or_create_baseline(
        email_normalized: email_normalized,
        field_name: field_name
      )

      baseline.update_sent_value(
        value: field_value,
        expires_in_days: 90
      )

      seeded_count += 1
    end

    seeded_count
  end

  # Seed mailing list records from a Loops contact response.
  #
  # Records every list Loops reports for the contact, `true` or `false`. A
  # LoopsListSubscription row means "this email has been on this list", so the
  # sync pipeline (LoopsDispatchWorker#filter_idempotent_lists and
  # #add_default_list_if_needed) never re-adds it after the contact leaves.
  # Self-service opt-outs record the same kind of row. The self-service path
  # diffs against live Loops instead of this table, so a contact can still opt
  # back in themselves.
  #
  # Loops' contacts/find currently drops a list the contact left instead of
  # returning `false`, so the protection mostly comes from recording each list
  # while it is still `true` (LoopsBaselineReconcilerWorker visits every
  # contact). Recording `false` covers responses that do include it.
  #
  # Returns the number of new rows.
  def self.seed_list_subscriptions_from_loops_response!(email_normalized, contact_hash)
    mailing_lists = contact_hash["mailingLists"] || contact_hash[:mailingLists] || {}
    return 0 unless mailing_lists.is_a?(Hash)

    list_ids = mailing_lists.select { |_id, subscribed| subscribed == true || subscribed == false }.keys.map(&:to_s)
    return 0 if list_ids.empty?

    # ON CONFLICT DO NOTHING: existing rows keep their subscribed_at, and a row
    # created concurrently by the sync or self-service path does not abort the
    # caller's transaction. subscribed_at comes from the database default.
    inserted = LoopsListSubscription.insert_all(
      list_ids.uniq.map { |list_id| { email_normalized: email_normalized, list_id: list_id } },
      unique_by: :idx_unique_loops_list_subscriptions,
      returning: [ :id ]
    )
    inserted.length
  end

  # Generate initial payload for new contacts (userGroup and source fields)
  def self.initial_payload_for_new_contact(sync_source)
    source_value = humanized_source(sync_source)
    now = Time.current

    payload = {
      "userGroup" => {
        value: "Hack Clubber",
        strategy: :upsert,
        modified_at: now
      },
      "source" => {
        value: source_value,
        strategy: :upsert,
        modified_at: now
      }
    }

    # Add default list if configured
    if (default_id = ENV["DEFAULT_LOOPS_LIST_ID"].presence)
      payload["mailingLists"] = {
        value: { default_id => true },
        strategy: :override,
        modified_at: now
      }
    end

    payload
  end

  # Generate humanized source string like "Airtable - Midnight RSVPs"
  def self.humanized_source(sync_source)
    type = sync_source.source.humanize
    name = sync_source.display_name || sync_source.source_id

    "#{type} - #{name}"
  end
end
