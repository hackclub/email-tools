require "test_helper"

class ProfileUpdateControllerTest < ActionDispatch::IntegrationTest
  def setup
    skip "Redis not available" unless REDIS_FOR_RATE_LIMITING.ping

    @email = "test@example.com"
    @email_normalized = EmailNormalizer.normalize(@email)

    # Clear rate limits before each test
    REDIS_FOR_RATE_LIMITING.del("rate:otp:#{@email_normalized}")

    cleanup

    # Mock LoopsService responses
    @mock_contact = {
      "firstName" => "John",
      "lastName" => "Doe",
      "genderSelfReported" => "male",
      "birthday" => "1990-01-15T00:00:00.000Z",
      "addressLine1" => "123 Main St",
      "addressLine2" => nil,
      "addressCity" => "Springfield",
      "addressState" => "IL",
      "addressZipCode" => "62701",
      "addressCountry" => "USA"
    }

    @mock_update_response = { "success" => true, "id" => "test_id_123" }

    # Set test transactional ID
    @original_transactional_id = ENV["LOOPS_OTP_TRANSACTIONAL_ID"]
    ENV["LOOPS_OTP_TRANSACTIONAL_ID"] = "test_transactional_id"
  end

  def teardown
    REDIS_FOR_RATE_LIMITING.del("rate:otp:#{@email_normalized}")
    cleanup

    ENV["LOOPS_OTP_TRANSACTIONAL_ID"] = @original_transactional_id if @original_transactional_id
  end

  def cleanup
    OtpVerification.where(email_normalized: @email_normalized).delete_all
    AuthenticatedSession.where(email_normalized: @email_normalized).delete_all
    LoopsContactChangeAudit.where(email_normalized: @email_normalized).delete_all
    LoopsOutboxEnvelope.where(email_normalized: @email_normalized).delete_all
    LoopsFieldBaseline.where(email_normalized: @email_normalized).delete_all
  end

  def with_singleton_method_stub(object, method_name, replacement)
    original = object.method(method_name)

    object.define_singleton_method(method_name) do |*args, **kwargs, &block|
      if replacement.respond_to?(:call)
        replacement.call(*args, **kwargs, &block)
      else
        replacement
      end
    end

    yield
  ensure
    object.define_singleton_method(method_name, original)
  end

  def with_loops(contact = @mock_contact)
    captured = []
    find = ->(**_args) { contact ? [ contact ] : [] }
    update = ->(email:, **payload) {
      captured << { email: email, payload: payload }
      @mock_update_response.dup
    }
    with_singleton_method_stub(LoopsService, :find_contact, find) do
      with_singleton_method_stub(LoopsService, :update_contact, update) do
        yield captured
      end
    end
  end

  # Runs the outbox dispatcher for this email, as LoopsDispatchWorker does every 10s
  def dispatch!
    LoopsDispatchWorker.new.send(:process_email, @email_normalized)
  end

  def last_envelope
    LoopsOutboxEnvelope.where(email_normalized: @email_normalized).order(:created_at).last
  end

  # Helper to authenticate and set up session
  def authenticate_user
    code = AuthenticationService.generate_otp(@email)

    with_singleton_method_stub(LoopsService, :send_transactional_email, ->(*_args, **_kwargs) { { "success" => true } }) do
      with_singleton_method_stub(AuthenticationService, :generate_otp, ->(_email) { code }) do
        post auth_otp_request_path, params: { email: @email }
      end
    end

    post auth_otp_verify_path, params: { code: code }
    with_singleton_method_stub(LoopsService, :find_contact, ->(**_args) { [ @mock_contact ] }) do
      follow_redirect! if response.redirect?
    end
  end

  test "edit requires authentication" do
    get profile_edit_path
    assert_redirected_to auth_otp_request_path
  end

  test "edit shows logout control when authenticated" do
    authenticate_user

    with_loops do
      get profile_edit_path
      assert_response :success
      assert_match(/Log out/i, response.body)
      assert_match(/#{Regexp.escape(auth_logout_path)}/, response.body)
    end
  end

  test "update requires authentication" do
    patch profile_path, params: { firstName: "Jane" }
    assert_redirected_to auth_otp_request_path
  end

  test "full flow: request OTP, verify, edit profile, queue update, and dispatch" do
    # Step 1: Request OTP
    code = AuthenticationService.generate_otp(@email)
    with_singleton_method_stub(LoopsService, :send_transactional_email, ->(*_args, **_kwargs) { { "success" => true } }) do
      with_singleton_method_stub(AuthenticationService, :generate_otp, ->(_email) { code }) do
        post auth_otp_request_path, params: { email: @email }
        assert_redirected_to auth_otp_verify_path
      end
    end

    # Step 2: Verify OTP
    post auth_otp_verify_path, params: { code: code }
    assert_redirected_to profile_edit_path
    follow_redirect!

    with_loops do |captured|
      # Step 3: Edit profile (should load data)
      get profile_edit_path
      assert_response :success
      assert_match(/John/, response.body)

      # Step 4: Update profile queues an outbox envelope instead of calling Loops directly
      patch profile_path, params: { firstName: "Jane" }
      assert_redirected_to profile_edit_path
      assert_match(/profile changes are saved/i, flash[:notice])
      assert_empty captured, "controller must queue via outbox, not call Loops directly"
      assert_equal 0, LoopsContactChangeAudit.where(email_normalized: @email_normalized).count

      envelope = last_envelope
      assert_not_nil envelope
      assert envelope.queued?
      assert envelope.self_service?
      assert_nil envelope.sync_source_id
      assert_equal "Jane", envelope.payload.dig("firstName", "value")
      assert_equal "upsert", envelope.payload.dig("firstName", "strategy")
      assert_equal "profile_update", envelope.provenance["purpose"]
      assert_equal "profile_edit", envelope.provenance["page"]
      assert_equal @email, envelope.provenance["authenticated_email"]
      assert_equal({ "firstName" => "John" }, envelope.provenance["observed"])
      assert envelope.provenance.dig("request", "ip").present?

      # Step 5: Dispatcher sends to Loops, updates baseline, and writes audit log
      dispatch!
      assert_equal 1, captured.size
      assert_equal @email_normalized, captured.first[:email]
      assert_equal({ firstName: "Jane" }, captured.first[:payload])
      assert envelope.reload.sent?

      audit = LoopsContactChangeAudit.find_by(email_normalized: @email_normalized, field_name: "firstName")
      assert_not_nil audit
      assert_equal true, audit.is_self_service
      assert_nil audit.sync_source_id
      assert_equal "John", audit.former_loops_value
      assert_equal "Jane", audit.new_loops_value
      assert_equal "upsert", audit.strategy
      assert_equal "test_id_123", audit.request_id
      assert_equal envelope.id, audit.provenance["outbox_envelope_id"]
      assert_equal "profile_update", audit.provenance["purpose"]
      assert_equal "Jane", LoopsFieldBaseline.find_by(email_normalized: @email_normalized, field_name: "firstName").last_sent_value
    end
  end

  test "update allows editing one address field when others already stored" do
    authenticate_user

    with_loops do |captured|
      patch profile_path, params: {
        addressLine1: "456 New St"
      }

      assert_redirected_to profile_edit_path
      assert_nil flash[:error]
      assert_empty captured

      dispatch!
      assert_equal 1, captured.size
      assert_equal({ addressLine1: "456 New St" }, captured.first[:payload])
    end
  end

  test "update allows partial address changes when unchanged required fields are resubmitted" do
    authenticate_user

    with_loops do |captured|
      patch profile_path, params: {
        addressLine1: "456 New St",
        addressCity: "Springfield",
        addressState: "IL",
        addressZipCode: "62701",
        addressCountry: "USA"
      }

      assert_redirected_to profile_edit_path
      assert_nil flash[:error]
      assert_empty captured

      dispatch!
      assert_equal 1, captured.size
      assert_equal({ addressLine1: "456 New St" }, captured.first[:payload])
    end
  end

  test "update clears addressLine2 with override strategy when editing a required address field" do
    authenticate_user

    contact_with_line2 = @mock_contact.merge("addressLine2" => "Apt 4")
    with_loops(contact_with_line2) do |captured|
      patch profile_path, params: {
        addressLine1: "456 New St",
        addressLine2: ""
      }

      assert_redirected_to profile_edit_path
      assert_nil flash[:error]

      envelope = last_envelope
      assert_equal "override", envelope.payload.dig("addressLine2", "strategy")
      assert_nil envelope.payload.dig("addressLine2", "value")

      dispatch!
      assert_equal 1, captured.size
      assert_equal({ addressLine1: "456 New St", addressLine2: nil }, captured.first[:payload])

      audit = LoopsContactChangeAudit.find_by(email_normalized: @email_normalized, field_name: "addressLine2")
      assert_not_nil audit
      assert_equal "Apt 4", audit.former_loops_value
      assert_nil audit.new_loops_value
      assert_equal "override", audit.strategy
    end
  end

  test "update validates address fields when no address previously stored" do
    authenticate_user

    no_address_contact = @mock_contact.merge(
      "addressLine1" => nil,
      "addressCity" => nil,
      "addressState" => nil,
      "addressZipCode" => nil,
      "addressCountry" => nil
    )

    with_loops(no_address_contact) do
      patch profile_path, params: {
        addressLine1: "456 New St"
      }

      assert_redirected_to profile_edit_path
      assert_match(/required/i, flash[:error])
      assert_nil last_envelope
    end
  end

  test "update allows editing addressLine2 independently" do
    authenticate_user

    with_loops do |captured|
      patch profile_path, params: {
        addressLine2: "Apt 5",
        birthdayYear: "",
        birthdayMonth: "",
        birthdayDay: ""
      }

      assert_redirected_to profile_edit_path
      assert_nil flash[:error]
      assert_empty captured

      dispatch!
      assert_equal 1, captured.size
      assert_equal @email_normalized, captured.first[:email]
      assert_equal({ addressLine2: "Apt 5" }, captured.first[:payload])
    end
  end

  test "update validates birthday fields" do
    authenticate_user

    with_loops do
      patch profile_path, params: {
        birthdayYear: "1991",
        birthdayMonth: "",
        birthdayDay: ""
      }

      assert_redirected_to profile_edit_path
      assert_match(/all fields.*required/i, flash[:error])
      assert_nil last_envelope
    end
  end

  test "update validates birthday date" do
    authenticate_user

    with_loops do
      patch profile_path, params: {
        birthdayYear: "1990",
        birthdayMonth: "13",
        birthdayDay: "32"
      }

      assert_redirected_to profile_edit_path
      assert_match(/Invalid date/i, flash[:error])
      assert_nil last_envelope
    end
  end

  test "update shows no changes message when nothing changed and does not queue" do
    authenticate_user

    with_loops do
      patch profile_path, params: {
        firstName: "John",
        lastName: "Doe",
        genderSelfReported: "male",
        birthdayYear: "1990",
        birthdayMonth: "1",
        birthdayDay: "15"
      }

      assert_redirected_to profile_edit_path
      assert_equal "No changes detected", flash[:notice]
      assert_nil last_envelope
    end
  end

  test "edit shows pending changes before dispatch and second identical submit is a noop" do
    authenticate_user

    with_loops do |captured|
      patch profile_path, params: { firstName: "Jane", birthdayYear: "1995", birthdayMonth: "6", birthdayDay: "20" }
      assert_equal 1, LoopsOutboxEnvelope.where(email_normalized: @email_normalized).count

      get profile_edit_path
      assert_response :success
      assert_match(/Saving your latest changes/, response.body)
      assert_select "input[name=firstName][value=Jane]"
      assert_select "input[name=birthdayYear][value='1995']"
      assert_select "input[name=birthdayMonth][value='6']"
      assert_select "input[name=birthdayDay][value='20']"

      # Second submit diffs against the pending state, not stale Loops state
      patch profile_path, params: { firstName: "Jane", birthdayYear: "1995", birthdayMonth: "6", birthdayDay: "20" }
      assert_equal "No changes detected", flash[:notice]
      assert_equal 1, LoopsOutboxEnvelope.where(email_normalized: @email_normalized).count

      dispatch!
      assert_equal 1, captured.size
      assert_equal({ firstName: "Jane", birthday: "1995-06-20T00:00:00.000Z" }, captured.first[:payload])
    end

    # After dispatch, pending banner disappears
    with_loops(@mock_contact.merge("firstName" => "Jane", "birthday" => "1995-06-20T00:00:00.000Z")) do
      get profile_edit_path
      assert_no_match(/Saving your latest changes/, response.body)
    end
  end

  test "a permanently failed send marks the envelope failed and writes no audit" do
    authenticate_user

    with_loops do
      patch profile_path, params: { firstName: "Jane" }
    end

    failing = ->(**_args) { raise LoopsService::ApiError.new(400, '{"message":"Email is blocked"}') }
    with_singleton_method_stub(LoopsService, :find_contact, ->(**_args) { [ @mock_contact ] }) do
      with_singleton_method_stub(LoopsService, :update_contact, failing) do
        dispatch!
      end
    end

    assert last_envelope.failed?
    assert_equal "self_service", last_envelope.error["stage"]
    assert_equal "email_blocked", last_envelope.error["category"]
    assert_equal 0, LoopsContactChangeAudit.where(email_normalized: @email_normalized).count
  end

  test "a transient failure keeps profile update envelope queued with backoff" do
    authenticate_user

    with_loops do
      patch profile_path, params: { firstName: "Jane" }
    end

    failing = ->(**_args) { raise LoopsService::ApiError.new(500, '{"message":"boom"}') }
    with_singleton_method_stub(LoopsService, :find_contact, ->(**_args) { [ @mock_contact ] }) do
      with_singleton_method_stub(LoopsService, :update_contact, failing) do
        dispatch!
      end
    end

    assert last_envelope.queued?
    assert_equal 1, last_envelope.attempt_count
    assert last_envelope.next_attempt_at > Time.current
    assert_equal true, last_envelope.error["transient"]
    assert_equal 0, LoopsContactChangeAudit.where(email_normalized: @email_normalized).count
  end

  test "update preserves nonstandard gender value when form submits empty" do
    authenticate_user

    nonstandard_contact = @mock_contact.merge("genderSelfReported" => "she/her")

    with_loops(nonstandard_contact) do |captured|
      patch profile_path, params: {
        firstName: "Jane",
        genderSelfReported: ""
      }

      assert_redirected_to profile_edit_path
      assert_nil flash[:error]

      dispatch!
      assert_equal 1, captured.size
      assert_equal @email_normalized, captured.first[:email]
      assert_equal({ firstName: "Jane" }, captured.first[:payload])
    end
  end

  test "update includes standard gender value when changed" do
    authenticate_user

    with_loops do |captured|
      patch profile_path, params: {
        genderSelfReported: "female"
      }

      assert_redirected_to profile_edit_path
      assert_nil flash[:error]

      dispatch!
      assert_equal 1, captured.size
      assert_equal({ genderSelfReported: "female" }, captured.first[:payload])
    end
  end

  test "update does not include blank fields in payload" do
    authenticate_user

    with_loops do |captured|
      patch profile_path, params: {
        firstName: "Jane",
        lastName: "",
        genderSelfReported: "",
        addressLine1: "",
        addressCity: "",
        addressState: "",
        addressZipCode: "",
        addressCountry: ""
      }

      assert_redirected_to profile_edit_path
      assert_nil flash[:error]

      dispatch!
      assert_equal 1, captured.size
      assert_equal({ firstName: "Jane" }, captured.first[:payload])
    end
  end

  test "pending profile update envelope does not leak into subscriptions page" do
    authenticate_user

    with_loops do
      patch profile_path, params: { firstName: "Jane" }
      assert last_envelope.queued?

      get subscriptions_path
      assert_response :success
      assert_no_match(/Saving your latest changes/, response.body)
    end
  end
end
