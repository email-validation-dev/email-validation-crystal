require "json"
require "base64"
require "openssl/hmac"
require "crypto/subtle"
require "http/headers"

module EmailValidation
  # Verifies webhook deliveries (the Standard Webhooks scheme) and signs payloads for local tests.
  module Webhooks
    alias HeaderInput = HTTP::Headers | Hash(String, String) | Hash(String, Array(String)) | Array({String, String})

    BASE64 = /\A(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?\z/

    # Checks a delivery and returns its event. `payload` is the raw request body. Header names match in any case;
    # several values of one name are joined with a space. Raises `WebhookVerificationError`.
    def self.verify(payload : String | Bytes, headers : HeaderInput, secret : String,
                    tolerance : Time::Span = DEFAULT_WEBHOOK_TOLERANCE, now : Time = Time.utc) : WebhookEvent
      body = payload.is_a?(String) ? payload.to_slice : payload
      msg_id = header(headers, "webhook-id")
      timestamp = header(headers, "webhook-timestamp")
      signatures = header(headers, "webhook-signature")
      if msg_id.empty? || timestamp.empty? || signatures.empty?
        raise WebhookVerificationError.new("Missing webhook headers.")
      end
      unless timestamp.valid_encoding? && timestamp.matches?(/\A[0-9]{1,12}\z/)
        raise WebhookVerificationError.new("Invalid webhook timestamp.")
      end
      if (now.to_unix - timestamp.to_i64).abs > tolerance.total_seconds
        raise WebhookVerificationError.new("Webhook timestamp is outside the allowed tolerance.")
      end
      expected = OpenSSL::HMAC.digest(:sha256, key(secret), signed_content(msg_id, timestamp, body))
      matched = false
      signatures.split(' ', remove_empty: true).each do |entry|
        entry = entry.rchop(',')
        version, sep, sig = entry.partition(',')
        # 44 characters: a signature is 32 bytes (a longer one is wrong, whatever it holds)
        next unless sep == "," && version == "v1" && sig.bytesize == 44 && sig.valid_encoding? && sig.matches?(BASE64)
        candidate = Base64.decode(sig)
        matched = true if candidate.size == expected.size && Crypto::Subtle.constant_time_compare(candidate, expected)
      end
      raise WebhookVerificationError.new("No webhook signature matched.") unless matched
      begin
        parsed = JSON.parse(String.new(body))
      rescue JSON::ParseException
        raise WebhookVerificationError.new("The webhook body is not JSON.")
      end
      object = parsed.as_h? || raise WebhookVerificationError.new("The webhook body is not JSON.")
      WebhookEvent.new(object)
    end

    # The `webhook-signature` value (`v1,<base64>`) for a payload: for local tests of a webhook handler.
    def self.sign(msg_id : String, timestamp : Int64, payload : String | Bytes, secret : String) : String
      body = payload.is_a?(String) ? payload.to_slice : payload
      "v1," + Base64.strict_encode(OpenSSL::HMAC.digest(:sha256, key(secret), signed_content(msg_id, timestamp.to_s, body)))
    end

    private def self.signed_content(msg_id : String, timestamp : String, body : Bytes) : Bytes
      io = IO::Memory.new
      io << msg_id << '.' << timestamp << '.'
      io.write(body)
      io.to_slice
    end

    private def self.key(secret : String) : Bytes
      raise WebhookVerificationError.new("Missing webhook secret.") if secret.empty?
      raw = secret.lchop("whsec_")
      unless !raw.empty? && raw.valid_encoding? && raw.matches?(BASE64)
        raise WebhookVerificationError.new("The webhook secret is not valid (expected whsec_ followed by base64).")
      end
      Base64.decode(raw)
    end

    private def self.header(headers : HeaderInput, name : String) : String
      values = [] of String
      case headers
      when HTTP::Headers
        headers.each { |k, vs| values.concat(vs) if k.compare(name, case_insensitive: true) == 0 }
      when Hash(String, String)
        headers.each { |k, v| values << v if k.compare(name, case_insensitive: true) == 0 }
      when Hash(String, Array(String))
        headers.each { |k, vs| values.concat(vs) if k.compare(name, case_insensitive: true) == 0 }
      else
        headers.each { |(k, v)| values << v if k.compare(name, case_insensitive: true) == 0 }
      end
      values.join(' ')
    end
  end
end
