require "json"
require "uri"

module EmailValidation
  # The API client. Construct it once and share it between fibers (and threads): it holds no per-call state.
  #
  # Crystal has no standard cancellation token, so calls cannot be cancelled from outside; bound one call with
  # `client.with_timeout(span)`.
  class Client
    DRAIN_RATE = 128 * 1024 # bytes per second
    DRAIN_CAP  = 4 * 1024 * 1024
    ERROR_BODY = 64 * 1024

    getter base_url : String
    getter timeout : Time::Span
    getter max_retries : Int32
    getter max_retry_wait : Time::Span
    getter transport : Transport

    @api_key : String
    @sleep : Proc(Time::Span, Nil)
    @clock : Proc(Time)
    @monotonic : Proc(Time::Span)
    @owns_transport : Bool

    # `sleep`, `clock` (the time `Retry-After` dates are read against) and `monotonic` (elapsed time for
    # `Bulk#wait`) are for tests.
    def initialize(api_key : String, base_url : String = DEFAULT_BASE_URL, timeout : Time::Span = 30.seconds,
                   max_retries : Int32 = 2, max_retry_wait : Time::Span = 10.seconds, transport : Transport? = nil,
                   sleep : Proc(Time::Span, Nil)? = nil, clock : Proc(Time)? = nil,
                   monotonic : Proc(Time::Span)? = nil)
      # visible ASCII, as every key is
      raise ArgumentError.new("api_key is required (visible ASCII characters, without whitespace)") if api_key.empty? || !api_key.each_byte.all?(0x21_u8..0x7e_u8)
      Client.check_base_url(base_url)
      raise ArgumentError.new("timeout must be greater than zero") unless timeout > Time::Span.zero
      @api_key = api_key
      @base_url = base_url.rstrip('/')
      @timeout = timeout
      @max_retries = Math.max(max_retries, 0)
      @max_retry_wait = max_retry_wait < Time::Span.zero ? Time::Span.zero : max_retry_wait
      @owns_transport = transport.nil?
      @transport = transport || HTTPTransport.new
      @sleep = sleep || ->(span : Time::Span) { ::sleep(span); nil }
      @clock = clock || -> { Time.utc }
      origin = Time.instant
      @monotonic = monotonic || -> { Time.instant - origin }
    end

    # :nodoc:
    def initialize(*, from other : Client, timeout : Time::Span)
      raise ArgumentError.new("timeout must be greater than zero") unless timeout > Time::Span.zero
      @api_key = other.@api_key
      @base_url = other.base_url
      @timeout = timeout
      @max_retries = other.max_retries
      @max_retry_wait = other.max_retry_wait
      @transport = other.transport
      @owns_transport = false
      @sleep = other.@sleep
      @clock = other.@clock
      @monotonic = other.@monotonic
    end

    # A client that shares this one's transport and settings with another per-attempt `timeout` (the per-call
    # request timeout). Closing it never closes the shared transport.
    def with_timeout(timeout : Time::Span) : Client
      Client.new(from: self, timeout: timeout)
    end

    # Closes the built-in transport (never one you passed in).
    def close : Nil
      @transport.close if @owns_transport
    end

    def bulk : Bulk
      Bulk.new(self)
    end

    def to_s(io : IO) : Nil
      io << "#<EmailValidation::Client base_url=" << base_url << " timeout=" << timeout << " api_key=[redacted]>"
    end

    def inspect(io : IO) : Nil
      to_s(io)
    end

    # Validates one address (`POST /v1/validate`). `timeout` is the time in seconds (5 to 15) the service may spend;
    # keep the client's `timeout` a few seconds above it.
    def validate(email : String, ip_address : String? = nil, timeout : Int32? = nil,
                 fresh : Bool? = nil) : ValidationResult
      body = JSON.build do |j|
        j.object do
          j.field "email", email
          j.field "ip_address", ip_address if ip_address
          j.field "timeout", timeout if timeout
          j.field "fresh", fresh unless fresh.nil?
        end
      end
      json_call(ValidationResult, "POST", "/v1/validate", body: body.to_slice)
    end

    def credits : Credits
      json_call(Credits, "GET", "/v1/credits")
    end

    # Credits used between `from` and `to` (`YYYY-MM-DD`, UTC), by `day` (default) or by `key`.
    def usage(from : String? = nil, to : String? = nil, group_by : String? = nil) : UsageResponse
      query = [] of {String, String}
      query << {"from", from} if from
      query << {"to", to} if to
      query << {"group_by", group_by} if group_by
      json_call(UsageResponse, "GET", "/v1/usage", query)
    end

    def status : ServiceStatus
      json_call(ServiceStatus, "GET", "/v1/status")
    end

    # :nodoc:
    def json_call(type : T.class, method : String, path : String,
                  query : Array({String, String}) = [] of {String, String}, body : Bytes? = nil,
                  idempotency_key : String? = nil) : T forall T
      resp, data = execute(method, path, query, body, body ? "application/json" : nil, "application/json", nil, false,
        idempotency_key: idempotency_key)
      resp.close
      Client.decode(type, data || Bytes.empty, resp)
    end

    # :nodoc:
    def self.decode(type : T.class, data : Bytes, resp : TransportResponse) : T forall T
      type.from_json(String.new(data))
    rescue JSON::ParseException
      raise Error.new(Errors::MSG_NOT_JSON, resp.status, "unexpected_response", resp.headers["X-Request-Id"]?)
    end

    # :nodoc:
    # Sends one call with the retry rules. A 2xx answer comes back: for a JSON call with its whole body read (within
    # the attempt's bound), for a transfer with its body to read (each read idle-bounded). `pass` statuses come back
    # like a 2xx. Anything else raises. `idempotency_key` (`Bulk#create`) makes a POST safe to send again: it is retried
    # after no answer like a GET, and its 2xx body is always read here, so an answer cut after its head is retried too.
    def execute(method : String, path : String, query : Array({String, String}), body : Bytes?,
                content_type : String?, accept : String, range : String?, transfer : Bool,
                pass : Array(Int32) = [] of Int32, idempotency_key : String? = nil) : {TransportResponse, Bytes?}
      url = build_url(path, query)
      headers = HTTP::Headers{
        "Authorization" => "Bearer #{@api_key}",
        "Accept"        => accept,
        "User-Agent"    => "email-validation-crystal/#{VERSION} (crystal #{Crystal::VERSION})",
      }
      headers["Content-Type"] = content_type if content_type
      headers["Range"] = range if range
      headers["Idempotency-Key"] = idempotency_key if idempotency_key
      drain = body ? (Math.min(body.size, DRAIN_CAP) / DRAIN_RATE).seconds : Time::Span.zero
      attempt = 0
      loop do
        request = TransportRequest.new(method, url, headers.dup, body, @timeout, transfer, drain)
        begin
          resp, data = run_attempt(request, transfer)
          data ||= read_whole(resp) if idempotency_key && (200..299).includes?(resp.status)
        rescue ex : ConnectionError
          if (method == "GET" || idempotency_key) && attempt < @max_retries
            @sleep.call(backoff(attempt))
            attempt += 1
            next
          end
          raise ex
        end
        # a header that quotes the key or an address is dropped: a request id goes into errors
        resp.headers.to_a.each { |name, values| resp.headers.delete(name) if values.any? { |v| quotes_request?(v) } }
        if (200..299).includes?(resp.status) && accept == CSV
          only_csv(resp)
        end
        if (200..299).includes?(resp.status) || pass.includes?(resp.status)
          return {resp, data}
        end
        error_body = data || begin
          read_capped(reader(resp), ERROR_BODY)
        rescue ConnectionError
          Bytes.empty
        ensure
          resp.close
        end
        error = error_from(resp, error_body)
        # a 409 with Retry-After: the first upload with this key is still being stored
        arriving = idempotency_key && resp.status == 409 && error.retry_after
        # a 429 or 503 of a proxy or gateway does not say whether the API got the request: like no answer
        ours = error.code != "unexpected_response" && error.request_id.try(&.starts_with?("req_"))
        repeatable = ours || method == "GET" || idempotency_key
        retryable = (resp.status == 429 || resp.status == 503) && error.code != "key_daily_cap" && repeatable
        if (arriving || retryable) && attempt < @max_retries
          wait = error.retry_after.try(&.seconds) || backoff(attempt)
          if wait <= @max_retry_wait
            @sleep.call(wait)
            attempt += 1
            next
          end
        end
        raise error
      end
    end

    # :nodoc:
    def retry_after(value : String?) : Int64?
      RetryAfter.parse(value, @clock.call)
    end

    # :nodoc:
    def sleep_for(span : Time::Span) : Nil
      @sleep.call(span)
    end

    # :nodoc:
    def elapsed : Time::Span
      @monotonic.call
    end

    # :nodoc:
    # The error of a non-2xx answer.
    def error_from(resp : TransportResponse, body : Bytes) : Error
      Errors.from_response(resp.status, resp.headers, body) { |text| quotes_request?(text) }
    end

    # :nodoc: the answer's body, read piece by piece
    def reader(resp : TransportResponse) : BoundedReader
      BoundedReader.new(resp, @timeout, ->own_cause(Exception))
    end

    # *cause*, or nil when a text of its chain quotes the key or an address (a transport of the caller's own may print
    # its request).
    private def own_cause(cause : Exception) : Exception?
      e : Exception? = cause
      while e
        return nil if quotes_request?(e.message || "")
        e = e.cause
      end
      cause
    end

    # Whether a text holds 12 characters of the key in a row, a shorter key as a whole, or an address (an @, or the %40
    # a URL has for it): a proxy in front of the API can repeat the request, and an error's text ends in logs.
    private def quotes_request?(text : String) : Bool
      return true if text.includes?('@') || text.includes?("%40")
      run = Math.min(12, @api_key.size)
      (0..@api_key.size - run).any? { |i| text.includes?(@api_key[i, run]) }
    end

    # The media type of a results file, and the `Accept` that asks for one.
    private CSV = "text/csv"

    # Refuses a 2xx that is not CSV, unread: a proxy's web page must never be taken for the results file.
    private def only_csv(resp : TransportResponse) : Nil
      type = (resp.headers["Content-Type"]? || "").split(';').first.strip.downcase
      return if type == CSV
      resp.close
      # any other header text is a stranger's and is not quoted
      said = {"text/html", "text/plain", "application/json"}.includes?(type) ? type : (type.empty? ? "no content type" : "another type")
      raise Error.new("The API answered with something other than CSV (HTTP #{resp.status}, #{said}).", resp.status,
        "unexpected_response", resp.headers["X-Request-Id"]?)
    end

    private def backoff(attempt : Int32) : Time::Span
      base = Math.min(8.0, 0.5 * (2.0 ** attempt))
      (base / 2 + Random.rand * base / 2).seconds
    end

    private def build_url(path : String, query : Array({String, String})) : String
      return base_url + path if query.empty?
      base_url + path + "?" + query.join('&') { |k, v| "#{URI.encode_www_form(k)}=#{URI.encode_www_form(v, space_to_plus: false)}" }
    end

    # One attempt, bounded by the client whatever the transport does: a JSON call as a whole (connect, send, whole
    # answer), a transfer by idleness up to the answer's head (the drain allowance after a blocked write and after the
    # last byte; for a transport that reports no progress, `timeout` plus the upload's size at 128 KiB/s).
    private def run_attempt(request : TransportRequest, transfer : Bool) : {TransportResponse, Bytes?}
      done = Channel(Exception | {TransportResponse, Bytes?}).new(1)
      transport = @transport
      spawn do
        resp = nil
        begin
          resp = transport.send(request)
          if transfer
            done.send({resp, nil})
          elsif (200..299).includes?(resp.status)
            done.send({resp, read_all(resp.body)})
          else
            # a JSON call reads its (capped) error body inside the attempt bound too
            done.send({resp, read_capped(resp.body, ERROR_BODY)})
          end
        rescue ex
          resp.try(&.close)
          done.send(ex)
        end
      end
      start = Time.instant
      size = request.body.try(&.size) || 0
      loop do
        limit = if !transfer
                  start + request.timeout + request.drain
                elsif last = request.last_progress
                  last + request.timeout + request.drain
                else
                  start + request.timeout + (size / DRAIN_RATE).seconds + request.drain
                end
        remaining = limit - Time.instant
        if remaining <= Time::Span.zero
          # an answer that arrived just now is still returned
          select
          when r = done.receive
            return settle(r)
          else
          end
          request.abort!
          spawn do
            late = done.receive
            late[0].close if late.is_a?(Tuple)
          end
          raise Errors.connection("timeout")
        end
        select
        when r = done.receive
          return settle(r)
        when timeout(remaining)
          next
        end
      end
    end

    private def settle(r : Exception | {TransportResponse, Bytes?}) : {TransportResponse, Bytes?}
      case r
      in Tuple
        r
      in TransportError
        raise Errors.connection(r.timeout? ? "timeout" : "connection_error", own_cause(r))
      in IO::TimeoutError
        raise Errors.connection("timeout", own_cause(r))
      in Exception
        raise Errors.connection("connection_error", own_cause(r))
      end
    end

    # A transfer's whole body, each read idle-bounded; closes it.
    private def read_whole(resp : TransportResponse) : Bytes
      reader = reader(resp)
      read_all(reader)
    ensure
      reader.try(&.close)
    end

    private def read_all(io : IO) : Bytes
      buf = IO::Memory.new
      IO.copy(io, buf)
      buf.to_slice
    end

    private def read_capped(io : IO, cap : Int32) : Bytes
      buf = Bytes.new(cap)
      total = 0
      while total < cap
        n = io.read(buf[total, cap - total])
        break if n == 0
        total += n
      end
      buf[0, total]
    end

    # :nodoc:
    def self.check_base_url(url : String) : Nil
      bad = ->(why : String) { ArgumentError.new("base_url #{why}") }
      raise bad.call("is not valid UTF-8") unless url.valid_encoding?
      rest = if url.starts_with?("https://")
               url[8..]
             elsif url.matches?(/\Ahttp:\/\/(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]*)?(?:\/|\z)/)
               url[7..]
             else
               raise bad.call("must start with https:// (http:// only to localhost, 127.0.0.1 or [::1])")
             end
      authority = rest.split(/[\/\\?#]/, 2)[0]? || ""
      host_part = authority.rpartition('@').last
      host = if host_part.starts_with?('[')
               close = host_part.index(']') || raise bad.call("names no host")
               host_part[1...close]
             else
               host_part.split(':', 2)[0]
             end
      decoded = IO::Memory.new
      i = 0
      bytes = host.to_slice
      while i < bytes.size
        b = bytes[i]
        if b == '%'.ord
          hex = i + 2 < bytes.size ? String.new(bytes[i + 1, 2]) : ""
          raise bad.call("names no host") unless hex.matches?(/\A[0-9A-Fa-f]{2}\z/)
          decoded.write_byte(hex.to_u8(16))
          i += 3
        else
          decoded.write_byte(b)
          i += 1
        end
      end
      d = decoded.to_slice
      raise bad.call("names no host") if d.empty? || d.any? { |c| c <= 0x20 || c == 0x7F }
      raise bad.call("names no host") if d.all? { |c| c == '.'.ord || c == ':'.ord }
    end
  end

  # :nodoc:
  # A body whose every read waits at most `idle`; its failures are `ConnectionError`s (`timeout` or
  # `connection_error`). The timer runs only while a read is pending.
  class BoundedReader < IO
    @failed : EmailValidation::Error? = nil
    @closed = false

    def initialize(@response : TransportResponse, @idle : Time::Span, @own : Exception -> Exception?)
    end

    def read(slice : Bytes) : Int32
      if f = @failed
        raise f
      end
      return 0 if slice.empty?
      ch = Channel(Int32 | Exception).new(1)
      buf = Bytes.new(slice.size)
      body = @response.body
      spawn do
        begin
          ch.send(body.read(buf))
        rescue ex
          ch.send(ex)
        end
      end
      select
      when r = ch.receive
        case r
        in Int32
          slice.copy_from(buf.to_unsafe, r)
          r
        in Exception
          raise fail(r.is_a?(IO::TimeoutError) || (r.is_a?(TransportError) && r.timeout?) ? "timeout" : "connection_error", r)
        end
      when timeout(@idle)
        # given up: closed off the caller's fiber, and never again by `close`
        @closed = true
        response = @response
        spawn { response.close }
        raise fail("timeout", nil)
      end
    end

    private def fail(code : String, cause : Exception?) : EmailValidation::Error
      e = cause.is_a?(EmailValidation::Error) ? cause : Errors.connection(code, cause && @own.call(cause))
      @failed = e
      e
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("read-only")
    end

    def close : Nil
      return if closed?
      @closed = true
      @response.close
    end

    def closed? : Bool
      @closed
    end
  end
end
