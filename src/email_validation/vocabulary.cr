module EmailValidation
  # The API's address.
  DEFAULT_BASE_URL = "https://api.email-validation.org"
  # The same API with EU data residency (addresses validated and stored in the EU).
  EU_BASE_URL = "https://api-eu.email-validation.org"
  # Addresses `<reason>@` this domain are free and answer that reason.
  SANDBOX_DOMAIN = "sandbox.email-validation.org"
  # How far a webhook timestamp may be from now.
  DEFAULT_WEBHOOK_TOLERANCE = 300.seconds

  # Status, reason, action, provider, job status and error code values are strings: a value this version does not
  # know yet arrives unchanged. These modules name the known ones.
  module Status
    VALID      = "valid"
    INVALID    = "invalid"
    CATCH_ALL  = "catch_all"
    UNKNOWN    = "unknown"
    DISPOSABLE = "disposable"
  end

  module Action
    SEND              = "send"
    SEND_WITH_CAUTION = "send_with_caution"
    REMOVE            = "remove"
    RETRY_LATER       = "retry_later"
  end

  STATUSES = [Status::VALID, Status::INVALID, Status::CATCH_ALL, Status::UNKNOWN, Status::DISPOSABLE]

  REASONS_BY_STATUS = {
    "valid" => %w(accepted alias normalized low_engagement high_engagement trusted_catch_all ai_agent role_account
      abuse_linked suppressed trap_pattern spamtrap complainer),
    "invalid"    => %w(no_mailbox no_inbound_mail invalid_syntax likely_typo no_dns mailbox_full unroutable unspecified),
    "catch_all"  => %w(catch_all role_catch_all forwarding_domain),
    "disposable" => %w(disposable),
    "unknown"    => %w(server_unavailable temporary_error greylisted anti_spam_block timeout internal_error),
  }

  REASONS = REASONS_BY_STATUS.values.flatten

  # The action that goes with each reason.
  REASON_ACTIONS = {
    "accepted" => "send", "alias" => "send", "normalized" => "send", "low_engagement" => "send_with_caution",
    "high_engagement" => "send", "trusted_catch_all" => "send", "ai_agent" => "send_with_caution",
    "role_account" => "send_with_caution", "abuse_linked" => "remove", "suppressed" => "remove",
    "trap_pattern" => "remove", "spamtrap" => "remove", "complainer" => "remove", "no_mailbox" => "remove",
    "no_inbound_mail" => "remove", "invalid_syntax" => "remove", "likely_typo" => "remove", "no_dns" => "remove",
    "mailbox_full" => "remove", "unroutable" => "remove", "unspecified" => "remove",
    "catch_all" => "send_with_caution", "role_catch_all" => "send_with_caution",
    "forwarding_domain" => "send_with_caution", "disposable" => "remove",
    "server_unavailable" => "retry_later", "temporary_error" => "retry_later", "greylisted" => "retry_later",
    "anti_spam_block" => "retry_later", "timeout" => "retry_later", "internal_error" => "retry_later",
  }

  ACTIONS = [Action::SEND, Action::SEND_WITH_CAUTION, Action::REMOVE, Action::RETRY_LATER]

  SMTP_PROVIDERS = %w(google microsoft yahoo apple zoho proton fastmail gmx yandex mailru amazon mimecast proofpoint
    barracuda other)

  BULK_JOB_STATUSES = %w(analyzing ready queued running cancelling finalizing completed failed cancelled expired)

  TERMINAL_BULK_JOB_STATUSES = %w(completed failed cancelled expired)

  BULK_JOB_ERROR_CODES = %w(invalid_csv too_many_rows empty_file email_column_not_found upload_missing
    pipeline_mismatch missing_results internal_error insufficient_credits upstream_capacity account_suspended
    billing_hold invalid_key forbidden_scope key_daily_cap upload_expired)

  # The API's error codes, in order, each with its HTTP status.
  ERROR_CODES = {
    "invalid_request"      => 400,
    "unauthorized"         => 401,
    "insufficient_credits" => 402,
    "forbidden"            => 403,
    "forbidden_origin"     => 403,
    "not_found"            => 404,
    "conflict"             => 409,
    "length_required"      => 411,
    "payload_too_large"    => 413,
    "rate_limited"         => 429,
    "abuse_throttled"      => 429,
    "key_daily_cap"        => 429,
    "internal_error"       => 500,
    "service_unavailable"  => 503,
    "upstream_capacity"    => 503,
  }

  CLIENT_ERROR_CODES = %w(connection_error timeout unexpected_response aborted)

  WEBHOOK_EVENTS = %w(bulk.completed bulk.failed credits.low credits.expiring webhook.test)

  # The `filter` values of a results download: `all` or one status.
  BULK_RESULTS_FILTERS = ["all"] + STATUSES

  def self.status?(value : String) : Bool
    STATUSES.includes?(value)
  end

  def self.reason?(value : String) : Bool
    REASONS.includes?(value)
  end

  # `sandbox_address("accepted")` is `accepted@sandbox.email-validation.org`.
  def self.sandbox_address(reason : String) : String
    "#{reason}@#{SANDBOX_DOMAIN}"
  end
end
