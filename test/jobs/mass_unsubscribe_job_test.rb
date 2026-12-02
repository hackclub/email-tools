require "test_helper"
require "minitest/mock"

class MassUnsubscribeJobTest < ActiveSupport::TestCase
  def setup
    @main_email = "zach@hackclub.com"
    @main_email_normalized = EmailNormalizer.normalize(@main_email)
    @alt_emails = [ "zach+test@hackclub.com", "zach+test2@hackclub.com" ]
    @all_normalized = [ @main_email_normalized ] + @alt_emails.map { |e| EmailNormalizer.normalize(e) }

    cleanup_records

    @original_transactional_id = ENV["LOOPS_ALT_UNSUBSCRIBE_RESULTS_TRANSACTIONAL_ID"]
    ENV["LOOPS_ALT_UNSUBSCRIBE_RESULTS_TRANSACTIONAL_ID"] ||= "test_alt_unsubscribe_results_id"
  end

  def teardown
    cleanup_records
    ENV["LOOPS_ALT_UNSUBSCRIBE_RESULTS_TRANSACTIONAL_ID"] = @original_transactional_id
  end

  def cleanup_records
    LoopsOutboxEnvelope.where(email_normalized: @all_normalized).delete_all
    LoopsContactChangeAudit.where(email_normalized: @all_normalized).delete_all
    LoopsFieldBaseline.where(email_normalized: @all_normalized).delete_all
    LoopsListSubscription.where(email_normalized: @all_normalized).delete_all
  end

  test "queues outbox envelopes without calling LoopsService.update_contact directly" do
    main_contact = { "email" => @main_email, "firstName" => "John", "lastName" => "Doe" }
    alt_contact1 = { "email" => @alt_emails[0], "firstName" => "Zach", "tags" => [ "test" ] }
    alt_contact2 = { "email" => @alt_emails[1], "lastName" => "Latta" }

    merged_fields = {
      "firstName" => "Zach",
      "lastName" => "Latta",
      "tags" => [ "test" ]
    }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) {
        case email
        when @main_email then [ main_contact ]
        when @alt_emails[0] then [ alt_contact1 ]
        when @alt_emails[1] then [ alt_contact2 ]
        else []
        end
      }) do
        Ai::ContactMergerService.stub(:call, merged_fields) do
          LoopsService.stub(:update_contact, ->(**_kwargs) { raise "MassUnsubscribeJob must not call update_contact directly" }) do
            MassUnsubscribeJob.new.perform(@main_email, @alt_emails)
          end
        end
      end
    end

    main_envelopes = LoopsOutboxEnvelope.for_email(@main_email_normalized).queued.order(:id).to_a
    assert_equal 1, main_envelopes.length
    main_env = main_envelopes.first
    assert main_env.self_service?
    assert_equal "alt_unsubscribe_merge", main_env.provenance["purpose"]
    assert_equal @alt_emails, main_env.provenance["source_emails"]
    assert_equal "Zach", main_env.payload.dig("firstName", "value")
    assert_equal "Latta", main_env.payload.dig("lastName", "value")
    assert_equal [ "test" ], main_env.payload.dig("tags", "value")

    @alt_emails.each do |alt|
      alt_normalized = EmailNormalizer.normalize(alt)
      alt_envs = LoopsOutboxEnvelope.for_email(alt_normalized).queued.to_a
      assert_equal 1, alt_envs.length
      assert alt_envs.first.self_service?
      assert_equal "alt_unsubscribe_merge", alt_envs.first.provenance["purpose"]
      assert_equal @main_email, alt_envs.first.provenance["merged_into"]
      assert_equal false, alt_envs.first.payload.dig("subscribed", "value")
    end

    # Audits are written by LoopsDispatchWorker after Loops confirms, not before dispatch
    assert_equal 0, LoopsContactChangeAudit.where(email_normalized: @all_normalized).count
  end

  test "end-to-end dispatch creates individual audit logs for merged fields and alt unsubscribes" do
    main_contact = { "email" => @main_email, "firstName" => "John", "lastName" => "Doe" }
    alt_contact1 = { "email" => @alt_emails[0], "subscribed" => true }
    alt_contact2 = { "email" => @alt_emails[1], "subscribed" => true }
    merged_fields = { "firstName" => "Zach", "lastName" => "Latta" }

    contacts_by_email = {
      @main_email => main_contact,
      @alt_emails[0] => alt_contact1,
      @alt_emails[1] => alt_contact2
    }

    update_calls = []

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) {
        contact = contacts_by_email[email]
        contact ? [ contact ] : []
      }) do
        Ai::ContactMergerService.stub(:call, merged_fields) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)

          LoopsService.stub(:update_contact, ->(email:, **kwargs) {
            update_calls << { email: email, kwargs: kwargs }
            { "success" => true, "id" => "req_#{update_calls.length}" }
          }) do
            LoopsDispatchWorker.new.perform
          end
        end
      end
    end

    # Verify main contact update and audits
    main_update = update_calls.find { |c| c[:email] == @main_email_normalized }
    assert_not_nil main_update
    assert_equal "Zach", main_update[:kwargs][:firstName]
    assert_equal "Latta", main_update[:kwargs][:lastName]

    main_audits = LoopsContactChangeAudit.where(email_normalized: @main_email_normalized)
                                         .where("provenance->>'purpose' = ?", "alt_unsubscribe_merge")
    assert_equal 2, main_audits.count

    first_name_audit = main_audits.find_by(field_name: "firstName")
    assert_not_nil first_name_audit
    assert_equal true, first_name_audit.is_self_service
    assert_equal "John", first_name_audit.former_loops_value
    assert_equal "Zach", first_name_audit.new_loops_value
    assert_equal "alt_unsubscribe_merge", first_name_audit.provenance["purpose"]
    assert_equal @alt_emails, first_name_audit.provenance["source_emails"]
    assert_not_nil first_name_audit.provenance["outbox_envelope_id"]

    # Verify alt unsubscribes and audits
    @alt_emails.each do |alt|
      alt_normalized = EmailNormalizer.normalize(alt)
      alt_update = update_calls.find { |c| c[:email] == alt_normalized }
      assert_not_nil alt_update
      assert_equal false, alt_update[:kwargs][:subscribed]

      audit = LoopsContactChangeAudit.where(email_normalized: alt_normalized, field_name: "subscribed")
                                     .where("provenance->>'purpose' = ?", "alt_unsubscribe_merge").last
      assert_not_nil audit, "Should create audit log for #{alt}"
      assert_equal true, audit.is_self_service
      assert_equal true, audit.former_loops_value
      assert_equal false, audit.new_loops_value
      assert_equal @main_email, audit.provenance["merged_into"]
      assert_not_nil audit.provenance["outbox_envelope_id"]
    end

    assert_equal 0, LoopsOutboxEnvelope.where(email_normalized: @all_normalized).queued.count
  end

  test "sanitizes merged fields and queues mailingLists separately" do
    main_contact = { "email" => @main_email }
    merged_fields_with_sensitive = {
      "email" => "should-be-removed",
      "id" => "should-be-removed",
      "userId" => "should-be-removed",
      "subscribed" => false,
      "unsubscribed" => false,
      "mailingLists" => { "list1" => true, "list2" => false },
      "firstName" => "Zach"
    }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) { [ main_contact ] }) do
        Ai::ContactMergerService.stub(:call, merged_fields_with_sensitive) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)
        end
      end
    end

    main_envelopes = LoopsOutboxEnvelope.for_email(@main_email_normalized).queued.order(:id).to_a
    assert_equal 2, main_envelopes.length

    profile_env = main_envelopes.first
    assert_nil profile_env.payload["email"]
    assert_nil profile_env.payload["id"]
    assert_nil profile_env.payload["userId"]
    assert_nil profile_env.payload["subscribed"]
    assert_nil profile_env.payload["unsubscribed"]
    assert_nil profile_env.payload["mailingLists"]
    assert_equal "Zach", profile_env.payload.dig("firstName", "value")

    lists_env = main_envelopes.second
    assert_equal [ "mailingLists" ], lists_env.payload.keys
    assert_equal({ "list1" => true }, lists_env.payload.dig("mailingLists", "value"))
  end

  test "batches main contact profile fields into groups of 50 envelopes" do
    main_contact = { "email" => @main_email }
    merged_fields = {}
    60.times { |i| merged_fields["field#{i}"] = "value#{i}" }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) { [ main_contact ] }) do
        Ai::ContactMergerService.stub(:call, merged_fields) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)
        end
      end
    end

    main_envelopes = LoopsOutboxEnvelope.for_email(@main_email_normalized).queued.order(:id).to_a
    assert_equal 2, main_envelopes.length
    assert_equal 50, main_envelopes.first.payload.length
    assert_equal 10, main_envelopes.second.payload.length
  end

  test "batches mailingLists into groups of 10 envelopes" do
    main_contact = { "email" => @main_email }
    mailing_lists = {}
    25.times { |i| mailing_lists["list#{i + 1}"] = true }

    merged_fields = {
      "firstName" => "Zach",
      "mailingLists" => mailing_lists
    }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) { [ main_contact ] }) do
        Ai::ContactMergerService.stub(:call, merged_fields) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)
        end
      end
    end

    main_envelopes = LoopsOutboxEnvelope.for_email(@main_email_normalized).queued.order(:id).to_a
    assert_equal 4, main_envelopes.length # 1 profile + 3 mailingLists batches (10, 10, 5)
    assert_equal "Zach", main_envelopes.first.payload.dig("firstName", "value")

    list_envelopes = main_envelopes[1..-1]
    assert_equal [ 10, 10, 5 ], list_envelopes.map { |e| e.payload.dig("mailingLists", "value").length }
  end

  test "handles empty mailingLists hash gracefully" do
    main_contact = { "email" => @main_email }
    merged_fields = {
      "firstName" => "Zach",
      "mailingLists" => {}
    }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) { [ main_contact ] }) do
        Ai::ContactMergerService.stub(:call, merged_fields) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)
        end
      end
    end

    main_envelopes = LoopsOutboxEnvelope.for_email(@main_email_normalized).queued.order(:id).to_a
    assert_equal 1, main_envelopes.length
    assert_equal "Zach", main_envelopes.first.payload.dig("firstName", "value")
    assert_nil main_envelopes.first.payload["mailingLists"]
  end

  test "skips already unsubscribed alt emails" do
    main_contact = { "email" => @main_email }
    alt_contact1 = { "email" => @alt_emails[0], "subscribed" => false }
    alt_contact2 = { "email" => @alt_emails[1], "subscribed" => true }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) {
        case email
        when @main_email then [ main_contact ]
        when @alt_emails[0] then [ alt_contact1 ]
        when @alt_emails[1] then [ alt_contact2 ]
        else []
        end
      }) do
        Ai::ContactMergerService.stub(:call, {}) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)
        end
      end
    end

    assert_equal 0, LoopsOutboxEnvelope.for_email(EmailNormalizer.normalize(@alt_emails[0])).count
    assert_equal 1, LoopsOutboxEnvelope.for_email(EmailNormalizer.normalize(@alt_emails[1])).queued.count
  end

  test "raises error if no contacts found" do
    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) { [] }) do
        assert_raises(RuntimeError) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)
        end
      end
    end

    assert_equal 0, LoopsOutboxEnvelope.where(email_normalized: @all_normalized).count
  end

  test "only creates audit logs for fields that actually changed when dispatched" do
    main_contact = { "email" => @main_email, "firstName" => "Zach", "lastName" => "Latta" }
    merged_fields = {
      "firstName" => "Zach", # Same value - should NOT create audit log
      "lastName" => "Smith"   # Different value - SHOULD create audit log
    }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) { [ main_contact ] }) do
        Ai::ContactMergerService.stub(:call, merged_fields) do
          MassUnsubscribeJob.new.perform(@main_email, @alt_emails)

          LoopsService.stub(:update_contact, ->(**_args) { { "success" => true, "id" => "test_id" } }) do
            LoopsDispatchWorker.new.perform
          end
        end
      end
    end

    audits = LoopsContactChangeAudit.where(email_normalized: @main_email_normalized)
                                    .where("provenance->>'purpose' = ?", "alt_unsubscribe_merge")
    assert_equal 1, audits.count

    last_name_audit = audits.find_by(field_name: "lastName")
    assert_not_nil last_name_audit
    assert_equal "Latta", last_name_audit.former_loops_value
    assert_equal "Smith", last_name_audit.new_loops_value
    assert_nil audits.find_by(field_name: "firstName")
  end

  test "uses EmailNormalizer.normalize on queued envelopes and dispatched audits" do
    mixed_main = "  ZACH@HackClub.com  "
    main_contact = { "email" => mixed_main, "firstName" => "John" }
    merged_fields = { "firstName" => "Zach" }

    LoopsService.stub(:send_transactional_email, ->(*_args) { { "success" => true } }) do
      LoopsService.stub(:find_contact, ->(email:) { [ main_contact ] }) do
        Ai::ContactMergerService.stub(:call, merged_fields) do
          MassUnsubscribeJob.new.perform(mixed_main, @alt_emails)

          env = LoopsOutboxEnvelope.for_email(@main_email_normalized).queued.last
          assert_not_nil env
          assert_equal @main_email_normalized, env.email_normalized

          LoopsService.stub(:update_contact, ->(**_args) { { "success" => true, "id" => "test_id" } }) do
            LoopsDispatchWorker.new.perform
          end
        end
      end
    end

    audit = LoopsContactChangeAudit.where(email_normalized: @main_email_normalized)
                                   .where("provenance->>'purpose' = ?", "alt_unsubscribe_merge").last
    assert_not_nil audit
    assert_equal @main_email_normalized, audit.email_normalized
  end
end
