require "test_helper"
require "minitest/mock"

# Request shapes for the Loops transactional template (content API) methods.
class LoopsServiceTemplatesTest < ActiveSupport::TestCase
  def capture
    calls = []
    fake = ->(method, url, body: nil) { calls << [ method, url, body ]; { "ok" => true } }
    LoopsService.stub(:make_request, fake) { yield }
    calls
  end

  test "lists transactional emails with page size and cursor" do
    calls = capture do
      LoopsService.list_transactional_emails
      LoopsService.list_transactional_emails(cursor: "abc+/=")
    end
    assert_equal [ :get, "#{LoopsService::API_URL}/transactional-emails?perPage=50", nil ], calls[0]
    assert_equal "#{LoopsService::API_URL}/transactional-emails?perPage=50&cursor=abc%2B%2F%3D", calls[1][1]
  end

  test "creates a transactional email, with a group only when given" do
    calls = capture do
      LoopsService.create_transactional_email(name: "Email Tools alert", transactional_group_id: "grp_1")
      LoopsService.create_transactional_email(name: "Other")
    end
    assert_equal [ :post, "#{LoopsService::API_URL}/transactional-emails", { name: "Email Tools alert", transactionalGroupId: "grp_1" } ], calls[0]
    assert_equal({ name: "Other" }, calls[1][2])
  end

  test "builds the get, draft, publish and email message URLs" do
    calls = capture do
      LoopsService.get_transactional_email("cm_1")
      LoopsService.ensure_transactional_draft("cm_1")
      LoopsService.publish_transactional_email("cm_1")
      LoopsService.get_email_message("msg_1")
      LoopsService.update_email_message("msg_1", { "subject" => "s" })
    end
    base = LoopsService::API_URL
    assert_equal [
      [ :get, "#{base}/transactional-emails/cm_1", nil ],
      [ :post, "#{base}/transactional-emails/cm_1/draft", {} ],
      [ :post, "#{base}/transactional-emails/cm_1/publish", {} ],
      [ :get, "#{base}/email-messages/msg_1", nil ],
      [ :post, "#{base}/email-messages/msg_1", { "subject" => "s" } ]
    ], calls
  end

  test "rejects blank or unsafe IDs before making a request" do
    calls = capture do
      assert_raises(ArgumentError) { LoopsService.get_transactional_email("") }
      assert_raises(ArgumentError) { LoopsService.publish_transactional_email("../contacts") }
      assert_raises(ArgumentError) { LoopsService.get_email_message("a?b") }
    end
    assert_empty calls
  end
end
