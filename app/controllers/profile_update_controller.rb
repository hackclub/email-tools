# Self-service profile editing (requires OTP auth, NOT admin auth).
#
# Changes go through the Loops outbox (LoopsOutboxEnvelope -> LoopsDispatchWorker)
# like every other Loops write, so they get the same per-email locking, rate
# limiting, baselines and LoopsContactChangeAudit rows (is_self_service = true).
class ProfileUpdateController < ApplicationController
  skip_before_action :authenticate_admin
  before_action :require_authenticated_session

  PROFILE_FIELDS = %w[firstName lastName genderSelfReported birthdayYear birthdayMonth birthdayDay addressLine1 addressLine2 addressCity addressState addressZipCode addressCountry].freeze

  REQUIRED_ADDRESS_FIELDS = %w[addressLine1 addressCity addressState addressZipCode addressCountry].freeze

  PURPOSE = "profile_update".freeze

  def edit
    @email = current_authenticated_email
    email_normalized = EmailNormalizer.normalize(@email)
    @pending = pending_envelopes(email_normalized)
    @profile = effective_profile(fetch_current_profile(@email), @pending)
  rescue => e
    Rails.logger.error("ProfileUpdateController#edit error: #{e.class} - #{e.message}")
    flash[:error] = "Failed to load profile. Please try again."
    redirect_to root_path
  end

  # Queues the change in the Loops outbox, the same pipeline the Airtable sync
  # and /subscriptions use. LoopsDispatchWorker sends it and writes the audit
  # log once Loops confirms; the page shows pending changes until then.
  def update
    email = current_authenticated_email
    email_normalized = EmailNormalizer.normalize(email)
    profile_params = params.permit(*PROFILE_FIELDS)

    # Recombine birthday fields if any are present
    birthday_fields = {
      year: profile_params["birthdayYear"],
      month: profile_params["birthdayMonth"],
      day: profile_params["birthdayDay"]
    }

    # Get effective profile (live Loops profile + any queued profile updates) to compare what changed
    pending = pending_envelopes(email_normalized)
    current_profile = effective_profile(fetch_current_profile(email), pending)

    # Check if birthday fields have changed from current values
    current_birthday = {
      year: current_profile["birthdayYear"],
      month: current_profile["birthdayMonth"],
      day: current_profile["birthdayDay"]
    }

    # Only check if birthday changed if at least one field is present
    birthday_fields_present = birthday_fields.values.any?(&:present?)
    birthday_changed = false

    if birthday_fields_present
      birthday_changed = birthday_fields[:year] != current_birthday[:year] ||
                         birthday_fields[:month] != current_birthday[:month] ||
                         birthday_fields[:day] != current_birthday[:day]
    end

    # If birthday changed, combine them
    if birthday_changed
      # Check if all required birthday fields are present
      if birthday_fields.values.all?(&:present?)
        begin
          # Combine into ISO8601 format: YYYY-MM-DDTHH:MM:SS.000Z
          year = birthday_fields[:year].to_i
          month = birthday_fields[:month].to_i
          day = birthday_fields[:day].to_i

          # Validate date
          date = Date.new(year, month, day)
          profile_params["birthday"] = date.strftime("%Y-%m-%dT00:00:00.000Z")
        rescue ArgumentError => e
          flash[:error] = "Invalid date: #{e.message}"
          redirect_to profile_edit_path
          return
        end
      else
        flash[:error] = "If editing birthday, all fields (year, month, day) are required"
        redirect_to profile_edit_path
        return
      end
    end

    # Remove birthday component fields from params (we've combined them into birthday)
    profile_params = profile_params.except("birthdayYear", "birthdayMonth", "birthdayDay")

    # Only include fields that have changed from current values AND have non-blank values
    # This ensures we don't send nil/empty values that would overwrite existing data
    # (upsert behavior: only update fields that are explicitly provided with values)
    fields_to_update = {}

    profile_params.each do |key, new_value|
      current_value = current_profile[key]

      # Normalize values for comparison (handle nil/empty strings)
      current_normalized = (current_value || "").to_s.strip
      new_normalized = (new_value || "").to_s.strip

      # Skip if values are the same
      next if new_normalized == current_normalized

      # Only include fields with non-blank values
      # This preserves existing values when form can't match them (e.g., nonstandard genders)
      # and follows upsert principle: only update fields explicitly set
      next unless new_value.present?

      fields_to_update[key] = new_value
    end

    # Handle addressLine2: if any REQUIRED address field is being edited, include it even if blank
    required_address_fields_being_edited = fields_to_update.keys.any? { |k| REQUIRED_ADDRESS_FIELDS.include?(k) }
    if required_address_fields_being_edited && profile_params.key?("addressLine2")
      # Check if addressLine2 changed
      current_line2 = (current_profile["addressLine2"] || "").to_s.strip
      new_line2 = (profile_params["addressLine2"] || "").to_s.strip
      if new_line2 != current_line2
        fields_to_update["addressLine2"] = profile_params["addressLine2"].presence
      end
    end

    if fields_to_update.empty?
      flash[:notice] = "No changes detected"
      redirect_to profile_edit_path
      return
    end

    # Validate address fields: if any REQUIRED address field is edited, all required ones must be present
    # Note: addressLine2 can be edited independently without requiring other fields
    required_address_fields_edited = fields_to_update.keys.any? { |k| REQUIRED_ADDRESS_FIELDS.include?(k) }
    if required_address_fields_edited
      missing_required = REQUIRED_ADDRESS_FIELDS.reject { |field| fields_to_update.key?(field) || current_profile[field].present? }
      if missing_required.any?
        flash[:error] = "If editing address, the following fields are required: #{missing_required.join(', ')}"
        redirect_to profile_edit_path
        return
      end
    end

    begin
      now = Time.current.iso8601
      payload = fields_to_update.transform_values do |new_value|
        {
          value: new_value,
          strategy: new_value.nil? ? :override : :upsert,
          modified_at: now
        }
      end

      LoopsOutboxEnvelope.create!(
        email_normalized: email_normalized,
        payload: payload,
        provenance: {
          sync_source_type: LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
          purpose: PURPOSE,
          initiated_by: "user",
          page: "profile_edit",
          authenticated_email: email,
          observed: current_profile.slice(*fields_to_update.keys),
          request: {
            ip: request.remote_ip,
            user_agent: request.user_agent.to_s.first(500),
            requested_at: now
          }
        },
        status: :queued
      )

      flash[:notice] = "Your profile changes are saved. They take effect within a minute."
      redirect_to profile_edit_path
    rescue => e
      Rails.logger.error("ProfileUpdateController#update error: #{e.class} - #{e.message}")
      flash[:error] = "Failed to update profile. Please try again."
      redirect_to profile_edit_path
    end
  end

  private

  # Self-service profile changes still waiting for LoopsDispatchWorker, oldest first
  def pending_envelopes(email_normalized)
    LoopsOutboxEnvelope.where(status: [ :queued, :sending ])
                       .self_service
                       .for_email(email_normalized)
                       .for_purpose(PURPOSE)
                       .order(:created_at)
                       .to_a
  end

  # Profile as it will be once pending profile envelopes are sent
  def effective_profile(profile, pending)
    effective = profile.dup
    pending.each do |envelope|
      envelope.payload.each do |field_name, field_data|
        next unless field_data.is_a?(Hash)

        value = field_data["value"]
        if field_name == "birthday" && value.present?
          year, month, day = parse_birthday_components(value)
          effective["birthdayYear"] = year
          effective["birthdayMonth"] = month
          effective["birthdayDay"] = day
        else
          effective[field_name] = value
        end
      end
    end
    effective
  end

  def parse_birthday_components(birthday_str)
    parsed_date = Time.parse(birthday_str)
    [ parsed_date.year.to_s, parsed_date.month.to_s, parsed_date.day.to_s ]
  rescue => e
    Rails.logger.warn("Failed to parse birthday: #{birthday_str} - #{e.message}")
    [ nil, nil, nil ]
  end

  def fetch_current_profile(email)
    contacts = LoopsService.find_contact(email: email)
    return {} if contacts.empty?

    contact = contacts.first

    birthday_year, birthday_month, birthday_day =
      if contact["birthday"].present?
        parse_birthday_components(contact["birthday"])
      else
        [ nil, nil, nil ]
      end

    {
      "firstName" => contact["firstName"],
      "lastName" => contact["lastName"],
      "genderSelfReported" => contact["genderSelfReported"],
      "birthdayYear" => birthday_year,
      "birthdayMonth" => birthday_month,
      "birthdayDay" => birthday_day,
      "addressLine1" => contact["addressLine1"],
      "addressLine2" => contact["addressLine2"],
      "addressCity" => contact["addressCity"],
      "addressState" => contact["addressState"],
      "addressZipCode" => contact["addressZipCode"],
      "addressCountry" => contact["addressCountry"]
    }
  end
end
