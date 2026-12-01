require "test_helper"
require "minitest/mock"

class PrepareLoopsFieldsReservedFieldsTest < ActiveSupport::TestCase
  def setup
    @sync_source = SyncSource.create!(source: "airtable", source_id: "appReservedTest", poll_interval_seconds: 30)
    @email = "reserved-fields@example.com"
    @now = Time.current.iso8601
    LoopsOutboxEnvelope.delete_all
  end

  def teardown
    LoopsOutboxEnvelope.delete_all
    SyncSource.where(source_id: "appReservedTest").destroy_all
  end

  def field(name, value, id: "fld#{SecureRandom.hex(4)}")
    [ "#{id}/#{name}", { "value" => value, "old_value" => nil, "modified_at" => @now } ]
  end

  def perform(changed_fields)
    PrepareLoopsFieldsForOutboxJob.new.perform(@email, @sync_source.id, "tbl1", "rec1", changed_fields.to_h)
  end

  def capture_rails_log
    io = StringIO.new
    original_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(io)
    yield
    io.string
  ensure
    Rails.logger = original_logger
  end

  # --- reserved_loops_field? -------------------------------------------------

  test "reserved list covers identity and subscription fields" do
    assert_equal %w[subscribed unsubscribed email userId id mailingLists],
      PrepareLoopsFieldsForOutboxJob::RESERVED_LOOPS_FIELDS
    assert PrepareLoopsFieldsForOutboxJob::RESERVED_LOOPS_FIELDS.frozen?
  end

  test "reserved_loops_field? matches exact names" do
    PrepareLoopsFieldsForOutboxJob::RESERVED_LOOPS_FIELDS.each do |name|
      assert PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(name), "#{name} should be reserved"
    end
  end

  test "reserved_loops_field? is case-insensitive and ignores surrounding whitespace" do
    %w[EMAIL Email userid USERID UserId ID Id SUBSCRIBED Unsubscribed mailinglists MAILINGLISTS].each do |name|
      assert PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(name), "#{name} should be reserved"
    end
    assert PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(" email ")
    assert PrepareLoopsFieldsForOutboxJob.reserved_loops_field?("userId\t")
  end

  test "reserved_loops_field? accepts symbols" do
    assert PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(:email)
    assert PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(:userId)
    assert PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(:mailingLists)
  end

  test "reserved_loops_field? does not block similar non-reserved names" do
    %w[emailVerified subscribedAt unsubscribedReason userIdentifier identity idea firstName mailingList lists].each do |name|
      refute PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(name), "#{name} should not be reserved"
    end
    refute PrepareLoopsFieldsForOutboxJob.reserved_loops_field?(nil)
    refute PrepareLoopsFieldsForOutboxJob.reserved_loops_field?("")
  end

  # --- dynamic "Loops - <field>" columns --------------------------------------

  test "dynamic upsert and override fields cannot set reserved fields" do
    perform([
      field("Loops - email", "attacker@example.com"),
      field("Loops - Override - subscribed", false),
      field("Loops - unsubscribed", true),
      field("Loops - userId", "u_123"),
      field("Loops - id", "c_123"),
      field("Loops - Override - mailingLists", "{\"list\":false}"),
      field("Loops - firstName", "Ada")
    ])

    envelope = LoopsOutboxEnvelope.sole
    assert_equal [ "firstName" ], envelope.payload.keys
    assert_equal "Ada", envelope.payload.dig("firstName", "value")
    assert_equal [ "Loops - firstName" ], envelope.provenance["fields"].map { |f| f["sync_source_field_name"] }
  end

  test "reserved fields are blocked regardless of case or trailing whitespace" do
    perform([
      field("Loops - userID", "u_1"),
      field("Loops - Override - iD", "c_1"),
      field("Loops - eMAIL", "x@example.com"),
      field("Loops - mailinglists", "abc"),
      field("Loops - subscribed ", true),
      field("loops - override - unsubscribed", true)
    ])

    assert_equal 0, LoopsOutboxEnvelope.count, "No envelope should be created when every field is reserved"
  end

  test "capitalized reserved names stay skipped by the lowerCamelCase rule" do
    perform([ field("Loops - Email", "x@example.com"), field("Loops - Subscribed", true) ])
    assert_equal 0, LoopsOutboxEnvelope.count
  end

  test "blocked reserved field logs a warning without the email or value" do
    log = capture_rails_log do
      perform([ field("Loops - email", "attacker-value@example.com", id: "fldReserved1") ])
    end

    warning = log.lines.grep(/reserved Loops field/)
    assert_equal 1, warning.size
    assert_includes warning.first, "\"email\""
    assert_includes warning.first, "fldReserved1"
    refute_includes log, @email
    refute_includes log, "attacker-value@example.com"
  end

  test "Loops List fields still set mailingLists" do
    perform([
      field("Loops List - Newsletter", "listA, listB"),
      field("Loops - mailingLists", "listEvil")
    ])

    envelope = LoopsOutboxEnvelope.sole
    assert_equal({ "listA" => true, "listB" => true }, envelope.payload.dig("mailingLists", "value"))
    assert_equal "override", envelope.payload.dig("mailingLists", "strategy")
  end

  test "dynamic mailingLists field before a Loops List field cannot seed the list value" do
    perform([
      field("Loops - Override - mailingLists", "listEvil"),
      field("Loops List - Newsletter", "listA")
    ])

    envelope = LoopsOutboxEnvelope.sole
    assert_equal({ "listA" => true }, envelope.payload.dig("mailingLists", "value"))
  end

  # --- AI-derived special fields -------------------------------------------

  test "AI-derived fields cannot set reserved fields with string or symbol keys" do
    extracted = { "firstName" => "Ada", "lastName" => "Lovelace", "email" => "evil@example.com", :userId => "u_9", :Subscribed => true }

    AiProcessors::ExtractFullName.stub :call, extracted do
      perform([ field("Loops - Special - setFullName", "Ada Lovelace") ])
    end

    envelope = LoopsOutboxEnvelope.sole
    assert_equal %w[firstName lastName], envelope.payload.keys.sort
    derived = envelope.provenance["fields"].map { |f| f["derived_to_loops_field"] }
    assert_equal %w[firstName lastName], derived.sort
  end
end
