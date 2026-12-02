require_relative "../lib/email_normalizer"
require "securerandom"

class MassUnsubscribeJob
  include Sidekiq::Worker
  sidekiq_options queue: :default, retry: 3

  PURPOSE = "alt_unsubscribe_merge".freeze
  PROFILE_FIELDS_BATCH_SIZE = 50
  MAILING_LISTS_BATCH_SIZE = 10

  def perform(main_email, alt_emails)
    # Track results for email notification
    results = {
      unsubscribed: [],
      already_unsubscribed: [],
      errors: [],
      profile_changes: []
    }

    begin
      all_emails = [ main_email ] + alt_emails

      # 1. Fetch contact data for all emails
      contacts_data = all_emails.map do |email|
        contacts = LoopsService.find_contact(email: email)
        contacts.first # Returns the contact hash or nil
      end.compact

      if contacts_data.empty?
        error_msg = "No contacts found for emails: #{all_emails.join(', ')}"
        Rails.logger.error("MassUnsubscribeJob: #{error_msg}")
        results[:errors] << error_msg
        send_results_email(main_email, results)
        raise "No contacts found"
      end

      # Get current profile to compare values
      current_profile = contacts_data.find { |c| c["email"] == main_email } || {}

      # 2. Use AI to merge contact fields
      merged_fields = Ai::ContactMergerService.call(contacts: contacts_data, main_email: main_email)

      # Sanitize merged fields: remove fields that shouldn't be updated
      merged_fields.delete("email")
      merged_fields.delete("id")
      merged_fields.delete("userId")
      merged_fields.delete("subscribed") # We don't want to accidentally change subscription status of the main account
      merged_fields.delete("unsubscribed") # Also remove unsubscribed field

      # Extract mailingLists before removing it - we'll handle it separately
      # mailingLists can be very large and cause API errors, so we batch it
      mailing_lists = merged_fields.delete("mailingLists")
      mailing_lists = {} unless mailing_lists.is_a?(Hash)

      # Track profile field changes (firstName, lastName, birthday, genderSelfReported, address fields)
      profile_fields_to_track = [ "firstName", "lastName", "birthday", "genderSelfReported",
                                  "addressLine1", "addressLine2", "addressCity", "addressState",
                                  "addressZipCode", "addressCountry" ]

      main_email_normalized = EmailNormalizer.normalize(main_email)
      now = Time.current.iso8601

      # 3. Queue main contact profile fields through the Loops outbox (without mailingLists).
      # Split into batches of 50 fields so each dispatched Loops request stays within API limits.
      if merged_fields.any?
        Rails.logger.info("MassUnsubscribeJob: Queueing #{merged_fields.length} profile fields for #{main_email_normalized}")
        merged_fields.each_slice(PROFILE_FIELDS_BATCH_SIZE) do |batch|
          batch_payload = batch.to_h.transform_values do |new_value|
            {
              value: new_value,
              strategy: :upsert,
              modified_at: now
            }
          end

          LoopsOutboxEnvelope.create!(
            email_normalized: main_email_normalized,
            payload: batch_payload,
            provenance: {
              sync_source_type: LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
              purpose: PURPOSE,
              source_emails: alt_emails,
              initiated_by: "user"
            },
            status: :queued
          )
        end
      end

      # 4. Queue mailingLists separately in batches of 10
      if mailing_lists.any?
        subscribed_lists = mailing_lists.select { |_id, subscribed| subscribed == true }

        if subscribed_lists.any?
          Rails.logger.info("MassUnsubscribeJob: Queueing #{subscribed_lists.length} mailing lists in batches of #{MAILING_LISTS_BATCH_SIZE}")

          subscribed_lists.to_a.each_slice(MAILING_LISTS_BATCH_SIZE) do |batch|
            LoopsOutboxEnvelope.create!(
              email_normalized: main_email_normalized,
              payload: {
                "mailingLists" => {
                  value: batch.to_h,
                  strategy: :override,
                  modified_at: now
                }
              },
              provenance: {
                sync_source_type: LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
                purpose: PURPOSE,
                source_emails: alt_emails,
                initiated_by: "user"
              },
              status: :queued
            )
          end
        end
      end

      # Record changed profile fields for the summary email.
      # LoopsDispatchWorker writes the LoopsContactChangeAudit rows and updates
      # LoopsFieldBaseline once Loops confirms each envelope.
      merged_fields.each do |field_name, new_value|
        next unless profile_fields_to_track.include?(field_name)

        former_value = current_profile[field_name] if current_profile.is_a?(Hash)
        baseline = LoopsFieldBaseline.find_by(
          email_normalized: main_email_normalized,
          field_name: field_name
        )
        former_loops_value = baseline&.last_sent_value || former_value

        next if normalize_for_comparison(former_loops_value) == normalize_for_comparison(new_value)

        results[:profile_changes] << {
          field: field_name,
          former_value: former_loops_value,
          new_value: new_value
        }
      end

      # 5. Queue alt email unsubscribes through the Loops outbox
      alt_emails.each do |alt|
        # Check if already unsubscribed before queueing
        alt_contact = contacts_data.find { |c| c["email"] == alt }
        if alt_contact && alt_contact["subscribed"] == false
          results[:already_unsubscribed] << alt
          next
        end

        alt_email_normalized = EmailNormalizer.normalize(alt)
        LoopsOutboxEnvelope.create!(
          email_normalized: alt_email_normalized,
          payload: {
            "subscribed" => {
              value: false,
              strategy: :override,
              modified_at: now
            }
          },
          provenance: {
            sync_source_type: LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
            purpose: PURPOSE,
            merged_into: main_email,
            initiated_by: "user"
          },
          status: :queued
        )

        results[:unsubscribed] << alt
      end

      # Send results email
      send_results_email(main_email, results)
    rescue => e
      error_msg = "Error processing unsubscribe for #{main_email}: #{e.class} - #{e.message}"
      Rails.logger.error("MassUnsubscribeJob: #{error_msg}")
      Rails.logger.error("MassUnsubscribeJob: Backtrace: #{e.backtrace.first(10).join("\n")}")
      results[:errors] << error_msg
      send_results_email(main_email, results)
      raise # Re-raise for Sidekiq retry
    end
  end

  private

  def normalize_for_comparison(value)
    case value
    when nil
      nil
    when String
      value.strip
    when Array, Hash
      value.to_json
    else
      value
    end
  end

  def send_results_email(main_email, results)
    transactional_id = ENV.fetch("LOOPS_ALT_UNSUBSCRIBE_RESULTS_TRANSACTIONAL_ID")

    # Build email body
    body_parts = []

    # Unsubscribed emails
    if results[:unsubscribed].any?
      body_parts << "Successfully unsubscribed #{results[:unsubscribed].length} alternate email(s):"
      results[:unsubscribed].each do |email|
        body_parts << "  • #{email}"
      end
      body_parts << ""
    end

    # Already unsubscribed emails
    if results[:already_unsubscribed].any?
      body_parts << "The following #{results[:already_unsubscribed].length} email(s) were already unsubscribed:"
      results[:already_unsubscribed].each do |email|
        body_parts << "  • #{email}"
      end
      body_parts << ""
    end

    # Profile changes
    if results[:profile_changes].any?
      body_parts << "Profile information was updated:"
      results[:profile_changes].each do |change|
        field_display = change[:field].gsub(/([A-Z])/, ' \1').strip.capitalize
        former_display = format_field_value(change[:former_value])
        new_display = format_field_value(change[:new_value])
        body_parts << "  • #{field_display}: #{former_display} → #{new_display}"
      end
      body_parts << ""
    end

    # Errors
    if results[:errors].any?
      body_parts << "Errors encountered:"
      results[:errors].each do |error|
        body_parts << "  • #{error}"
      end
      body_parts << ""
    end

    # If nothing happened
    if results[:unsubscribed].empty? && results[:already_unsubscribed].empty? &&
       results[:profile_changes].empty? && results[:errors].empty?
      body_parts << "No changes were made to your account."
    end

    body = body_parts.join("\n")

    begin
      Rails.logger.info("MassUnsubscribeJob: Attempting to send results email to #{main_email}")
      Rails.logger.info("MassUnsubscribeJob: Transactional ID: #{transactional_id}")
      Rails.logger.info("MassUnsubscribeJob: Email body length: #{body.length} characters")

      response = LoopsService.send_transactional_email(
        email: main_email,
        transactional_id: transactional_id,
        data_variables: { body: body }
      )

      Rails.logger.info("MassUnsubscribeJob: Sent results email to #{main_email}, response: #{response.inspect}")
      logger.info("MassUnsubscribeJob: Sent results email to #{main_email}") if respond_to?(:logger)
    rescue => e
      error_msg = "MassUnsubscribeJob: Failed to send results email to #{main_email}: #{e.class} - #{e.message}"
      Rails.logger.error(error_msg)
      Rails.logger.error("MassUnsubscribeJob: Backtrace: #{e.backtrace.first(5).join("\n")}")
      logger.error(error_msg) if respond_to?(:logger)
      # Don't raise - email failure shouldn't fail the job
    end
  end

  def format_field_value(value)
    return "empty" if value.nil? || value == ""
    return value.to_s if value.is_a?(String) || value.is_a?(Numeric)
    return value.to_json if value.is_a?(Array) || value.is_a?(Hash)
    value.to_s
  end
end
