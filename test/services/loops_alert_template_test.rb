require "test_helper"

class LoopsAlertTemplateTest < ActiveSupport::TestCase
  # Records every call and answers from canned responses, standing in for
  # LoopsService so no request reaches Loops.
  class FakeLoops
    attr_reader :calls
    attr_accessor :pages, :draft_response, :publish_response, :source_message, :source_template, :error_on

    def initialize
      @calls = []
      @pages = [ page([ template("cm_other", "OTP Login Code") ]) ]
      @source_template = { "id" => "cm_otp", "publishedEmailMessageId" => "msg_otp", "transactionalGroupId" => "grp_email_tools" }
      @source_message = {
        "fromName" => "Hack Club", "fromEmail" => "team", "replyToEmail" => "noreply@hackclub.com",
        "languageCode" => "en", "emailFormat" => "styled", "subject" => "{data.otp_code} - Hack Club Login Code",
        "lmx" => "<Style themeId=\"theme_1\" />\n<H1>{data.otp_code}</H1>"
      }
      @draft_response = { "id" => "cm_alert", "url" => "https://app.loops.so/transactional/cm_alert",
                          "draftEmailMessageId" => "msg_draft", "draftEmailMessageContentRevisionId" => "rev_1" }
      @publish_response = { "id" => "cm_alert", "url" => "https://app.loops.so/transactional/cm_alert",
                            "publishedEmailMessageId" => "msg_draft", "draftEmailMessageId" => nil,
                            "dataVariables" => %w[subject body cc] }
    end

    def self.page(data, next_cursor = nil)
      { "pagination" => { "nextCursor" => next_cursor }, "data" => data }
    end

    def self.template(id, name, published: "msg_#{id}")
      { "id" => id, "name" => name, "url" => "https://app.loops.so/transactional/#{id}",
        "publishedEmailMessageId" => published, "transactionalGroupId" => "grp_email_tools" }
    end

    def page(...) = self.class.page(...)
    def template(...) = self.class.template(...)

    def list_transactional_emails(cursor: nil)
      record(:list, cursor)
      @pages.shift || page([])
    end

    def get_transactional_email(id)
      record(:get_transactional, id)
      @source_template
    end

    def get_email_message(id)
      record(:get_message, id)
      @source_message
    end

    def create_transactional_email(name:, transactional_group_id: nil)
      record(:create, name, transactional_group_id)
      @draft_response
    end

    def ensure_transactional_draft(id)
      record(:ensure_draft, id)
      @draft_response
    end

    def update_email_message(id, attributes)
      record(:update, id, attributes)
      @revision = (@revision || 1) + 1
      { "id" => id, "contentRevisionId" => "rev_#{@revision}" }
    end

    def publish_transactional_email(id)
      record(:publish, id)
      @publish_response
    end

    def names
      calls.map(&:first)
    end

    private

    def record(name, *args)
      @calls << [ name, *args ]
      raise error_on[1] if error_on && error_on[0] == name
    end
  end

  setup do
    @loops = FakeLoops.new
  end

  def ensure!(**kwargs)
    LoopsAlertTemplate.ensure!(source_transactional_id: "cm_otp", loops: @loops, **kwargs)
  end

  test "returns an existing published template without changing anything" do
    @loops.pages = [
      FakeLoops.page([ FakeLoops.template("cm_a", "OTP Login Code") ], "cursor_2"),
      FakeLoops.page([ FakeLoops.template("cm_alert_old", "Email Tools alert") ])
    ]

    result = ensure!

    assert_equal :existing, result.status
    assert_equal "cm_alert_old", result.id
    assert_equal [ :list, :list ], @loops.names
    assert_equal "cursor_2", @loops.calls[1][1]
  end

  test "creates, configures and publishes the template from the OTP template's sender" do
    result = ensure!

    assert_equal :created, result.status
    assert_equal "cm_alert", result.id
    assert_equal [ :list, :get_transactional, :get_message, :create, :update, :update, :publish ], @loops.names

    _, name, group = @loops.calls.find { |c| c.first == :create }
    assert_equal "Email Tools alert", name
    assert_equal "grp_email_tools", group

    _, message_id, attrs = @loops.calls.find { |c| c.first == :update }
    assert_equal "msg_draft", message_id
    assert_equal "rev_1", attrs["expectedRevisionId"]
    assert_equal "{data.subject}", attrs["subject"]
    assert_equal "Hack Club", attrs["fromName"]
    assert_equal "team", attrs["fromEmail"]
    assert_equal "noreply@hackclub.com", attrs["replyToEmail"]
    assert_not attrs.key?("languageCode"), "Loops rejects languageCode without translations enabled"
    assert_equal "styled", attrs["emailFormat"]
    assert_equal "{data.cc}", attrs["ccEmail"]
    assert_not attrs.key?("dataVariablesFallbacks"), "fallbacks go in a second update, after {data.cc} exists"
    assert_equal "<Style themeId=\"theme_1\" />\n<Paragraph>{data.body}</Paragraph>", attrs["lmx"]
    assert_equal [ :publish, "cm_alert" ], @loops.calls.last

    fallback_update = @loops.calls.select { |c| c.first == :update }.last
    assert_equal [ :update, "msg_draft", { "dataVariablesFallbacks" => { "cc" => "" }, "expectedRevisionId" => "rev_2" } ], fallback_update
  end

  test "leaves out the theme when the OTP template has none" do
    @loops.source_message = @loops.source_message.merge("lmx" => "<Paragraph>{data.otp_code}</Paragraph>")
    ensure!
    _, _, attrs = @loops.calls.find { |c| c.first == :update }
    assert_equal "<Paragraph>{data.body}</Paragraph>", attrs["lmx"]
  end

  test "finishes an unpublished template from an earlier run instead of creating a duplicate" do
    @loops.pages = [ FakeLoops.page([ FakeLoops.template("cm_alert", "Email Tools alert", published: nil) ]) ]

    result = ensure!

    assert_equal :finished, result.status
    assert_equal "cm_alert", result.id
    refute_includes @loops.names, :create
    assert_equal [ :ensure_draft, "cm_alert" ], @loops.calls.find { |c| c.first == :ensure_draft }
    assert_includes @loops.names, :publish
  end

  test "dry run only reads" do
    result = ensure!(dry_run: true)

    assert_equal :would_create, result.status
    assert_nil result.id
    assert_equal "{data.subject}", result.message_attributes["subject"]
    assert_equal [ :list, :get_transactional, :get_message ], @loops.names
  end

  test "dry run reports an unpublished template it would finish" do
    @loops.pages = [ FakeLoops.page([ FakeLoops.template("cm_alert", "Email Tools alert", published: nil) ]) ]
    result = ensure!(dry_run: true)
    assert_equal :would_finish, result.status
    assert_equal "cm_alert", result.id
    refute_includes @loops.names, :ensure_draft
  end

  test "refuses to pick between duplicate templates" do
    @loops.pages = [ FakeLoops.page([ FakeLoops.template("cm_1", "Email Tools alert"), FakeLoops.template("cm_2", "Email Tools alert") ]) ]
    error = assert_raises(LoopsAlertTemplate::Error) { ensure! }
    assert_match "cm_1, cm_2", error.message
    assert_equal [ :list ], @loops.names
  end

  test "needs the OTP template ID" do
    error = assert_raises(LoopsAlertTemplate::Error) do
      LoopsAlertTemplate.ensure!(source_transactional_id: " ", loops: @loops)
    end
    assert_match "LOOPS_OTP_TRANSACTIONAL_ID", error.message
    refute_includes @loops.names, :create
  end

  test "stops before creating anything when the OTP template is not published" do
    @loops.source_template = @loops.source_template.merge("publishedEmailMessageId" => nil)
    assert_raises(LoopsAlertTemplate::Error) { ensure! }
    refute_includes @loops.names, :create
  end

  test "stops before creating anything when the OTP template has no sender" do
    @loops.source_message = @loops.source_message.merge("fromEmail" => "")
    assert_raises(LoopsAlertTemplate::Error) { ensure! }
    refute_includes @loops.names, :create
  end

  test "turns Loops API errors into a clear error and does not publish after a failed update" do
    @loops.error_on = [ :update, LoopsService::ApiError.new(409, { message: "contentRevisionId is stale" }.to_json) ]
    error = assert_raises(LoopsAlertTemplate::Error) { ensure! }
    assert_match "409", error.message
    assert_match "stale", error.message
    refute_includes @loops.names, :publish
  end

  test "fails when the created draft has no revision ID" do
    @loops.draft_response = @loops.draft_response.except("draftEmailMessageContentRevisionId")
    error = assert_raises(LoopsAlertTemplate::Error) { ensure! }
    assert_match "draftEmailMessageContentRevisionId", error.message
    refute_includes @loops.names, :update
  end

  test "fails when the published template lacks the subject or body variable" do
    @loops.publish_response = @loops.publish_response.merge("dataVariables" => [ "body" ])
    error = assert_raises(LoopsAlertTemplate::Error) { ensure! }
    assert_match "subject", error.message
  end

  test "fails when the list response is malformed" do
    @loops.pages = [ { "error" => "nope" } ]
    assert_raises(LoopsAlertTemplate::Error) { ensure! }
  end
end
