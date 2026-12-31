require "json"

module EmailValidation
  # The base of every failure of an API call. Branch on the class or on `code`, never on `message`.
  # Its string form shows the kind, status, code and request id; never the key, a request body or an address.
  class Error < Exception
    # The HTTP status, or 0 when no answer arrived (or the call was refused before sending).
    getter status : Int32
    # An API error code (`rate_limited`, ...) or a client code (`connection_error`, `timeout`, `unexpected_response`,
    # `aborted`).
    getter code : String
    # The envelope's `error.request_id`, else the `X-Request-Id` header, else nil.
    getter request_id : String?
    # Whole seconds from `Retry-After`, else nil.
    getter retry_after : Int64?

    def initialize(message : String, @status : Int32, @code : String, @request_id : String? = nil,
                   @retry_after : Int64? = nil, cause : Exception? = nil)
      super(message, cause)
    end

    # The kind's name, e.g. `RateLimitError`.
    def kind : String
      self.class.name.split("::").last
    end

    def to_s(io : IO) : Nil
      io << kind << " (status " << status << ", code " << code << ", request id " << (request_id || "none") << "): "
      io << message
    end

    def inspect(io : IO) : Nil
      io << "#<" << self.class.name << " "
      to_s(io)
      io << ">"
    end
  end

  # 400, 411, 413, any other 4xx without its own kind, a malformed job id, a range answered without 206.
  class InvalidRequestError < Error; end

  # 401.
  class AuthenticationError < Error; end

  # 402: nothing was charged.
  class InsufficientCreditsError < Error; end

  # 403.
  class PermissionDeniedError < Error; end

  # 404.
  class NotFoundError < Error; end

  # 409.
  class ConflictError < Error; end

  # 429.
  class RateLimitError < Error; end

  # 503.
  class ServiceUnavailableError < Error; end

  # 500, any other status of 500 or more, and any other status that is not 2xx (a redirect included).
  class ServerError < Error; end

  # No HTTP answer: `connection_error`, `timeout` (an attempt, or the deadline of `Bulk#wait`), `aborted`.
  class ConnectionError < Error; end

  # A webhook delivery that failed verification. Not an `Error`: no API call is involved.
  class WebhookVerificationError < Exception; end

  # :nodoc:
  module Errors
    MSG_NOT_JSON      = "The API answered with something other than JSON."
    MSG_UNREACHABLE   = "The API could not be reached."
    MSG_TIMEOUT       = "The request timed out."
    MSG_ABORTED       = "The request was aborted."
    MSG_BAD_JOB_ID    = "Not a bulk job id (expected job_ followed by 22 letters and digits)."
    MSG_RANGE_REFUSED = "This download cannot be fetched in parts: use filter \"all\" (or valid, invalid or " \
                        "unknown alone with escape_formulas false) and columns \"original\" with a range."
    MSG_PART_MISMATCH = "The partial download does not match the result file."

    def self.connection(code : String, cause : Exception? = nil) : ConnectionError
      message = case code
                when "timeout" then MSG_TIMEOUT
                when "aborted" then MSG_ABORTED
                else                MSG_UNREACHABLE
                end
      ConnectionError.new(message, 0, code, cause: cause)
    end

    # The error for a non-2xx answer: kind from the status, code and message from a known envelope. The block says
    # whether a text quotes the key or an address: such a message or request id is left out.
    def self.from_response(status : Int32, headers : HTTP::Headers, body : Bytes, & : String -> Bool) : Error
      code = "unexpected_response"
      message = "Unexpected HTTP #{status} from the API."
      request_id = nil
      begin
        parsed = JSON.parse(String.new(body))
        if (err = parsed.as_h?.try(&.["error"]?).try(&.as_h?))
          if (c = err["code"]?.try(&.as_s?)) && ERROR_CODES.has_key?(c)
            code = c
            said = err["message"]?.try(&.as_s?)
            message = said && !(yield said) ? said : c
          end
          id = err["request_id"]?.try(&.as_s?)
          request_id = id if id && !(yield id)
        end
      rescue JSON::ParseException | ArgumentError
        # not JSON: the generic message stays
      end
      build(status, message, code, request_id || headers["X-Request-Id"]?, RetryAfter.parse(headers["Retry-After"]?))
    end

    def self.build(status : Int32, message : String, code : String, request_id : String?,
                   retry_after : Int64?) : Error
      case status
      when 401      then AuthenticationError.new(message, status, code, request_id, retry_after)
      when 402      then InsufficientCreditsError.new(message, status, code, request_id, retry_after)
      when 403      then PermissionDeniedError.new(message, status, code, request_id, retry_after)
      when 404      then NotFoundError.new(message, status, code, request_id, retry_after)
      when 409      then ConflictError.new(message, status, code, request_id, retry_after)
      when 429      then RateLimitError.new(message, status, code, request_id, retry_after)
      when 503      then ServiceUnavailableError.new(message, status, code, request_id, retry_after)
      when 400..499 then InvalidRequestError.new(message, status, code, request_id, retry_after)
      else               ServerError.new(message, status, code, request_id, retry_after)
      end
    end
  end

  # :nodoc:
  module RetryAfter
    MONTHS = %w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

    # Whole seconds: digits only, or an HTTP date against `now` (rounded up, never negative). Anything else is nil.
    def self.parse(value : String?, now : Time = Time.utc) : Int64?
      return nil unless value && value.valid_encoding?
      v = value.strip(' ')
      return nil if v.empty?
      if v.each_char.all?(&.ascii_number?)
        return v.to_i64? || Int64::MAX
      end
      date = http_date(v)
      return nil unless date
      span = date - now
      return 0_i64 if span <= Time::Span.zero
      secs = span.total_nanoseconds
      whole = (secs / 1_000_000_000).floor
      whole += 1 if whole * 1_000_000_000 < secs
      whole.to_i64
    end

    # IMF-fixdate, RFC 850 and asctime; a missing zone counts as UTC.
    def self.http_date(v : String) : Time?
      if m = v.match(/\A[A-Z][a-z]{2}, ([0-9]{2}) ([A-Z][a-z]{2}) ([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2})(?: GMT)?\z/)
        build(m[3].to_i, m[2], m[1].to_i, m[4].to_i, m[5].to_i, m[6].to_i)
      elsif m = v.match(/\A[A-Z][a-z]+, ([0-9]{2})-([A-Z][a-z]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})(?: GMT)?\z/)
        yy = m[3].to_i
        build(yy < 70 ? 2000 + yy : 1900 + yy, m[2], m[1].to_i, m[4].to_i, m[5].to_i, m[6].to_i)
      elsif m = v.match(/\A[A-Z][a-z]{2} ([A-Z][a-z]{2}) ([ 0-9][0-9]) ([0-9]{2}):([0-9]{2}):([0-9]{2}) ([0-9]{4})\z/)
        build(m[6].to_i, m[1], m[2].strip.to_i, m[3].to_i, m[4].to_i, m[5].to_i)
      end
    end

    private def self.build(year, month_name, day, hour, minute, second) : Time?
      month = MONTHS.index(month_name)
      return nil unless month
      Time.utc(year, month + 1, day, hour, minute, second)
    rescue ArgumentError
      nil
    end
  end
end
