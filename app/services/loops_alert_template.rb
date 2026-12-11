# Sets up "Email Tools alert", the Loops transactional email that
# AlertNotifier sends alerts through, with the Loops content API.
#
# Alerts must come from Email Tools, like its other transactional emails (OTP
# login codes and alt-unsubscribe results), not from another team's template.
# So the template copies its group, sender, reply-to, format and theme from
# Email Tools' OTP template (LOOPS_OTP_TRANSACTIONAL_ID), and adds:
#   subject: {data.subject}
#   body:    {data.body}
#   cc:      {data.cc}, optional (fallback ""), for ALERT_EMAIL_CC
#
# It is idempotent: if a published "Email Tools alert" exists it is returned
# untouched; an unpublished one (an earlier run that stopped half-way) is
# finished instead of duplicated. With dry_run it only reads.
class LoopsAlertTemplate
  NAME = "Email Tools alert".freeze
  SUBJECT = "{data.subject}".freeze
  BODY_LMX = "<Paragraph>{data.body}</Paragraph>".freeze
  CC_EMAIL = "{data.cc}".freeze
  REQUIRED_VARIABLES = %w[subject body].freeze
  # Sender fields copied from the source (OTP) template's published message.
  # Not languageCode: Loops answers 400 "Translations are not enabled for this
  # team" when an update sets it, even to the source's own value.
  COPIED_FIELDS = %w[fromName fromEmail replyToEmail emailFormat].freeze
  MAX_PAGES = 100

  class Error < StandardError; end

  Result = Struct.new(:id, :status, :url, :group_id, :message_attributes, keyword_init: true)

  def self.ensure!(**kwargs)
    new(**kwargs).ensure!
  end

  def initialize(source_transactional_id: ENV["LOOPS_OTP_TRANSACTIONAL_ID"], dry_run: false, loops: LoopsService)
    @source_transactional_id = source_transactional_id.to_s.strip
    @dry_run = dry_run
    @loops = loops
  end

  # Returns a Result whose status is :existing, :created, :finished (an
  # unpublished template from an earlier run was published), or, with
  # dry_run, :would_create / :would_finish.
  def ensure!
    existing = find_existing
    if existing && existing["publishedEmailMessageId"].present?
      return Result.new(id: existing["id"], status: :existing, url: existing["url"],
                        group_id: existing["transactionalGroupId"])
    end

    attributes, group_id = message_attributes_from_source

    if @dry_run
      return Result.new(id: existing&.dig("id"), status: existing ? :would_finish : :would_create,
                        url: existing&.dig("url"), group_id: group_id, message_attributes: attributes)
    end

    draft = if existing
      @loops.ensure_transactional_draft(existing["id"])
    else
      @loops.create_transactional_email(name: NAME, transactional_group_id: group_id)
    end
    transactional_id = require_value(draft, "id", "creating the template")
    message_id = require_value(draft, "draftEmailMessageId", "creating the template's draft")
    revision_id = require_value(draft, "draftEmailMessageContentRevisionId", "creating the template's draft")

    # Loops checks dataVariablesFallbacks keys against the variables already
    # in the message (400 "Unknown keys in dataVariablesFallbacks: cc"), so
    # set the content first and the fallbacks in a second update.
    fallbacks = attributes["dataVariablesFallbacks"]
    updated = @loops.update_email_message(message_id, attributes.except("dataVariablesFallbacks").merge("expectedRevisionId" => revision_id))
    if fallbacks.present?
      next_revision_id = require_value(updated, "contentRevisionId", "updating the template's draft")
      @loops.update_email_message(message_id, "dataVariablesFallbacks" => fallbacks, "expectedRevisionId" => next_revision_id)
    end
    published = @loops.publish_transactional_email(transactional_id)
    require_value(published, "publishedEmailMessageId", "publishing the template")
    check_variables!(published)

    Result.new(id: transactional_id, status: existing ? :finished : :created,
               url: published["url"] || draft["url"], group_id: group_id, message_attributes: attributes)
  rescue LoopsService::ApiError => e
    raise Error, "Loops API error #{e.status_code}: #{e.message}"
  end

  private

  def find_existing
    matches = []
    cursor = nil
    MAX_PAGES.times do
      page = @loops.list_transactional_emails(cursor: cursor)
      raise Error, "Loops returned no transactional email list" unless page.is_a?(Hash) && page["data"].is_a?(Array)

      matches.concat(page["data"].select { |t| t["name"] == NAME })
      cursor = page.dig("pagination", "nextCursor")
      break if cursor.blank?
    end
    raise Error, "Gave up listing transactional emails after #{MAX_PAGES} pages" if cursor.present?

    if matches.size > 1
      ids = matches.map { |t| t["id"] }.join(", ")
      raise Error, "Found #{matches.size} transactional emails named #{NAME.inspect} (#{ids}); keep one and delete the rest in Loops"
    end
    matches.first
  end

  def message_attributes_from_source
    raise Error, "LOOPS_OTP_TRANSACTIONAL_ID is not set; it is the template the alert template copies its sender from" if @source_transactional_id.empty?

    source = @loops.get_transactional_email(@source_transactional_id)
    message_id = require_value(source, "publishedEmailMessageId", "reading the OTP template (it must be published)")
    message = @loops.get_email_message(message_id)
    raise Error, "Loops returned no email message for the OTP template" unless message.is_a?(Hash)

    attributes = COPIED_FIELDS.each_with_object({}) do |field, attrs|
      attrs[field] = message[field] unless message[field].nil?
    end
    raise Error, "The OTP template has no sender (fromName/fromEmail)" if attributes["fromName"].blank? || attributes["fromEmail"].blank?

    attributes.merge!(
      "subject" => SUBJECT,
      "previewText" => "",
      "ccEmail" => CC_EMAIL,
      "dataVariablesFallbacks" => { "cc" => "" },
      "lmx" => [ style_tag(message["lmx"]), BODY_LMX ].compact.join("\n")
    )
    [ attributes, source["transactionalGroupId"].presence ]
  end

  # Reuse the OTP template's theme so alerts look like Email Tools' other emails.
  def style_tag(lmx)
    lmx.to_s[%r{<Style\b[^>]*/>}]
  end

  def check_variables!(published)
    variables = Array(published["dataVariables"])
    missing = REQUIRED_VARIABLES - variables
    return if missing.empty?

    raise Error, "Published template #{published['id']} is missing data variable(s): #{missing.join(', ')}"
  end

  def require_value(response, key, step)
    value = response.is_a?(Hash) ? response[key] : nil
    raise Error, "Loops response had no #{key} when #{step}" if value.blank?

    value
  end
end
