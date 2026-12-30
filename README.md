# email-validation.org Crystal SDK

The official Crystal client for the [email-validation.org](https://email-validation.org) API: validate addresses,
read credits, usage and service status, run bulk jobs and verify webhooks. It uses Crystal's standard library only
(its own small HTTP/1.1 client on the standard sockets and OpenSSL, `JSON`, `OpenSSL::HMAC`), and needs Crystal 1.22
or later (tested on Crystal 1.22.3).

Documentation: https://email-validation.org/docs/sdks/crystal/

## Install

Name it in your `shard.yml`:

```yaml
dependencies:
  email_validation:
    github: email-validation-dev/email-validation-crystal
    version: ~> 1.0
```

Then `shards install` and `require "email_validation"`.

## Quick start

```crystal
require "email_validation"

client = EmailValidation::Client.new(ENV["EV_API_KEY"])
result = client.validate("accepted@sandbox.email-validation.org")
puts "#{result.status} #{result.reason} #{result.action}"
```

Every result has one of five statuses: `valid`, `invalid`, `catch_all`, `unknown` and `disposable`, with a reason
and the action to take (`send`, `send_with_caution`, `remove`, `retry_later`). Addresses at
`sandbox.email-validation.org` are free and answer the reason in their local part.

## Client options

```crystal
require "email_validation"

client = EmailValidation::Client.new(
  ENV["EV_API_KEY"],
  base_url: EmailValidation::EU_BASE_URL, # EU data residency; default DEFAULT_BASE_URL
  timeout: 30.seconds,                    # per attempt
  max_retries: 2,                         # retries after the first attempt
  max_retry_wait: 10.seconds,             # longest Retry-After wait accepted
)
quick = client.with_timeout(5.seconds) # the same client with another timeout, for some calls
puts quick.validate("accepted@sandbox.email-validation.org").status
```

- `api_key`: required, visible ASCII characters only, no whitespace (an `ArgumentError` otherwise).
- `base_url`: `https://` only (plain `http://` only to `localhost`, `127.0.0.1` or `[::1]`). `EU_BASE_URL` sends
  every call to the EU deployment.
- `timeout`: for JSON calls the bound of the whole attempt (connect, send, the whole answer); for transfers (a file
  upload, results) an idle bound: the attempt fails only when no byte moves for that long.
- `with_timeout(span)`: a client that shares this one's transport and settings with another `timeout` (the
  per-call request timeout).
- `max_retries`, `max_retry_wait`: see "Retries, timeouts and cancellation".
- `transport:`: your own `EmailValidation::Transport` (see "Bring your own HTTP client").

## Validate an address

```crystal
require "email_validation"

client = EmailValidation::Client.new(ENV["EV_API_KEY"])
result = client.validate("accepted@sandbox.email-validation.org", timeout: 10, fresh: false)
# disposable: a throwaway address, its check finished or not
if result.action == EmailValidation::Action::REMOVE || result.disposable
  puts "refuse this address: #{result.reason}"
end
puts result.did_you_mean || "no suggestion"
puts result.smtp_provider || "provider unknown"
```

For a sign-up form, follow the
[sign-up guide's rules](https://email-validation.org/docs/guides/signup-form-validation/#decide). They also
refuse a throwaway address whose check did not finish: its action is `retry_later`, but `disposable` is true.

`timeout` here (5 to 15 seconds) is the time the service may spend on the check; keep the client's `timeout` a few
seconds above it. `ip_address:` passes the signer's IP address. Values the SDK does not know yet (a new reason or
provider) arrive as the API's string.

## Credits, usage and status

```crystal
require "email_validation"

client = EmailValidation::Client.new(ENV["EV_API_KEY"])
credits = client.credits
puts "#{credits.balance} credits, #{credits.lots.size} lots"
usage = client.usage(from: "2026-11-01", to: "2026-11-21", group_by: "day")
usage.days.each { |day| puts "#{day.date}: #{day.credits_used}" }
puts client.status.components.api
```

## Bulk jobs

```crystal
require "email_validation"

client = EmailValidation::Client.new(ENV["EV_API_KEY"])
job = client.bulk.create(emails: ["accepted@sandbox.email-validation.org", "catch_all@sandbox.email-validation.org"])
job = client.bulk.wait(job.id, on_progress: ->(j : EmailValidation::BulkJob) { puts "#{j.status} #{j.processed}"; nil })

if job.status == "completed"
  # all rows, to a file, resumed after an interruption: mail only the rows whose ev_action is "send"
  bytes = client.bulk.download(job.id, Path.new("results.csv"))
  puts "#{bytes} bytes in results.csv"
else
  # failed, cancelled or expired; or still ready: it could not start, e.g. insufficient_credits
  # (buy credits, then client.bulk.start(job.id))
  raise "job #{job.id}: #{job.status} (#{job.error_code || "-"})"
end
```

Each example creates one job: copy one of them, not several (every `create` is a new job, and a job that starts uses
credits). From a file, created with `start: false` and reviewed before it starts, then the calls on a job:

```crystal
require "email_validation"

client = EmailValidation::Client.new(ENV["EV_API_KEY"])
job = client.bulk.create(file: Path.new("list.csv"), column: "email", has_header: true, start: false)

# start: false: the job is analyzed first, and a start before it is ready answers 409. Poll until it is ready.
deadline = Time.instant + 10.minutes
while job.status == "analyzing" && Time.instant < deadline
  sleep 5.seconds
  job = client.bulk.get(job.id)
end
abort "not ready: #{job.status}" unless job.status == "ready" # still analyzing at the deadline, or failed

puts "#{job.id}: #{job.unique_emails} addresses to check"
```

Stop here and look at the number: nothing has started, and nothing is charged yet. Starting a list of your own spends
credits, at most one for each address counted. To start it, use the id printed above:

```crystal
require "email_validation"

client = EmailValidation::Client.new(ENV["EV_API_KEY"])
id = "job_3Fv8QpL2xM7nC1rT9kW4yB" # the id printed above
client.bulk.start(id)
job = client.bulk.wait(id, interval: 5.seconds, timeout: 30.minutes,
  on_progress: ->(j : EmailValidation::BulkJob) { puts "#{j.status} #{j.processed}"; nil })
if job.status == "completed"
  csv = client.bulk.results(job.id, filter: ["valid", "catch_all"])
  client.bulk.results(job.id) { |io| IO.copy(io, STDOUT) }
  first = client.bulk.results(job.id, range: "bytes=0-1048575")
  bytes = client.bulk.download(job.id, Path.new("results.csv"))
  puts "#{csv.size} #{first.size} #{bytes}"
end
```

- `create`: exactly one of `emails:` (a list, sent as JSON) or `file:`: `Bytes` or `String` (the contents, never a
  path), a `Path`, or an `IO` read to the end; `content_type:` `text/csv` (default) or `text/plain`.
  `idempotency_key:` keeps a list from being checked twice (see "Retries, timeouts and cancellation").
- A job created with `start: false` is analyzed first and then waits in `ready`: call `start` once it is `ready` (a
  start while it is still `analyzing` answers `409`), then `wait`. `wait` returns a terminal job, or a `ready` job
  with an `error_code` (its start was refused); check `job.status` before reading results.
- `results`: `filter:` `"all"`, one status or a list of statuses; `columns:` `"original"` or `"email_only"`;
  `escape_formulas:`. The block form streams the body. With `range:` the answer must be a part, else
  `InvalidRequestError` (ask for `filter: "all"`, or `valid`, `invalid` or `unknown` alone with
  `escape_formulas: false`, and the original columns).
- `download` writes into `<path>.<job id>.<shape>.part` and moves it onto `path` when complete; a file already at
  `path` is replaced (its permission bits kept; a symbolic link is followed) and never resumed. With `resume: true`
  (default) an interrupted call of the same job and shape continues its part file. If a call fails because the part
  does not match the result file, call again with `resume: false`. Run one download per destination at a time;
  leftover `*.part` files beside the destination can be deleted.
- The part file is never opened through a link: a symbolic link, directory or other non-file at its name is a
  `File::Error` before any request and is left there. Only your own part file with one name (no other hard link) is
  continued; any other is replaced, never appended to. A new part file is readable only by its owner (`0600`), and so
  is a new file at `path`; one left by an older version is set to `0600` when continued. On Windows a part file is
  never continued (each call starts from the first byte), the files get default permissions, and a new part file is
  created under a temporary name beside it, then renamed onto its name.

## Handle errors

```crystal
require "email_validation"

client = EmailValidation::Client.new(ENV["EV_API_KEY"])
begin
  client.validate("accepted@sandbox.email-validation.org")
rescue e : EmailValidation::InsufficientCreditsError
  puts "buy credits (#{e.request_id})"
rescue e : EmailValidation::RateLimitError
  puts "slow down, retry after #{e.retry_after || "a moment"} s"
rescue e : EmailValidation::Error
  puts "#{e.kind} #{e.status} #{e.code}"
end
```

Every failure of a call is an `EmailValidation::Error` with `status` (0 when no answer arrived), `code`, `message`,
`request_id` and `retry_after`. Kinds: `InvalidRequestError`, `AuthenticationError`, `InsufficientCreditsError`,
`PermissionDeniedError`, `NotFoundError`, `ConflictError`, `RateLimitError`, `ServiceUnavailableError`,
`ServerError` and `ConnectionError` (`connection_error`, `timeout`). Branch on the class or on `code`, never on
`message`. Wrong arguments raise `ArgumentError` before any request.

## Retries, timeouts and cancellation

- The API's 429 and 503 answers are retried for every call (they are never charged), up to `max_retries`, after
  `Retry-After` when the API sends one (if it is not longer than `max_retry_wait`), else after a short growing, jittered
  backoff. `key_daily_cap` is not retried: it resets the next day.
- A `429` or `503` of something in between (a proxy, a gateway) does not say whether the API got the request: after it
  only a read, and a list with its `Idempotency-Key`, are sent again. A check sent twice could be charged twice.
  Starting a list again yourself is safe: a list that has begun is returned as it is and charged once, so do not cancel
  it because of such an answer.
- Results are taken only from an answer that says `text/csv`. A web page in its place (a company proxy, the sign-in page
  of a hotel network) is an error that names the status and the type, and an older results file stays as it was. If you
  put an HTTP client of your own into the SDK, it has to pass the answer's `Content-Type` on: without it, results are
  refused.
- A network failure or timeout is retried only for GET calls and `bulk.create`: a validation, a start or a cancel that
  got no answer may already have been applied, so it is never sent again. Nothing else is retried.
- `bulk.create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list whose answer was lost is
  sent again and still makes one job, charged once. That key is random and ends with the call. **If your program may
  run twice** (a cron job, a queue, a restart), pass your own `idempotency_key`, the same for the same list, such as
  the SHA-256 of the file: within 24 hours the API answers with the first job, also when that one failed or was
  canceled. The API does not compare the content: another list of the same size under the same key gets the first job.
  The same key with another size, type or option is a `ConflictError`. A conflict with a `Retry-After` means the first
  upload is still being stored: look for its job before you send the list without that key.
- A `bulk.create` that still ends with `timeout` or `connection_error` may have created the job (with `start` true it
  runs and is charged). Call it again with the same key of your own. Without one, before creating it again, look under
  Bulk lists in the dashboard (https://email-validation.org/app/bulk/), where an API job is an "Untitled list" with
  its upload time. A webhook cannot tell you: an API job only notifies the endpoint passed as `webhook_endpoint_id`,
  and only when it ends.
- Timeouts: see `timeout` under "Client options". A results stream fails with `timeout` when a read waits longer
  than `timeout`.
- Cancellation: not available in this language (Crystal has no standard cancellation token). Bound a call with
  `client.with_timeout(span)`; `bulk.wait` takes its own `timeout:`.

## Verify webhooks

```crystal
require "email_validation"

secret = ENV["EV_WEBHOOK_SECRET"]
raw_body = %({"type":"webhook.test","timestamp":"2026-11-21T12:00:00.000Z","data":{"endpoint_id":"we_1"}})
headers = HTTP::Headers{"webhook-id" => "msg_1", "webhook-timestamp" => Time.utc.to_unix.to_s}
headers["webhook-signature"] = EmailValidation::Webhooks.sign("msg_1", Time.utc.to_unix, raw_body, secret)
begin
  event = EmailValidation::Webhooks.verify(raw_body, headers, secret)
  puts event.type
rescue e : EmailValidation::WebhookVerificationError
  puts e.message
end
```

Pass the raw request body (`String` or `Bytes`), never a re-encoded one. Headers can be `HTTP::Headers` (as
`HTTP::Server` gives them), a `Hash(String, String)`, a `Hash(String, Array(String))` or an array of pairs; names
match in any case. `tolerance:` (default `DEFAULT_WEBHOOK_TOLERANCE`, 5 minutes) bounds the timestamp's age.
Deliveries can repeat: deduplicate on `webhook-id`, and answer 2xx quickly. `webhook.test` events come from "Send
test" in the dashboard.

## Constants

```crystal
require "email_validation"

puts EmailValidation::STATUSES.join(", ")
puts EmailValidation::REASONS_BY_STATUS["unknown"].size
puts EmailValidation::TERMINAL_BULK_JOB_STATUSES.includes?("completed")
puts EmailValidation.sandbox_address("no_mailbox")
puts EmailValidation::EU_BASE_URL
```

Also `REASONS`, `REASON_ACTIONS`, `ACTIONS`, `SMTP_PROVIDERS`, `BULK_JOB_STATUSES`, `BULK_JOB_ERROR_CODES`,
`ERROR_CODES`, `WEBHOOK_EVENTS`, `DEFAULT_BASE_URL`, `SANDBOX_DOMAIN`, `DEFAULT_WEBHOOK_TOLERANCE`, `VERSION`, and
`EmailValidation.status?` / `EmailValidation.reason?`.

## Bring your own HTTP client

```crystal
require "email_validation"

class LoggingTransport < EmailValidation::Transport
  def initialize(@inner : EmailValidation::Transport = EmailValidation::HTTPTransport.new)
  end

  def send(request : EmailValidation::TransportRequest) : EmailValidation::TransportResponse
    STDERR.puts request # method and URL only: never the key or the body
    @inner.send(request)
  end
end

client = EmailValidation::Client.new(ENV["EV_API_KEY"], transport: LoggingTransport.new)
puts client.credits.balance
```

A transport gets a `TransportRequest` (method, URL, headers, the whole body, `timeout`, `transfer?`) and returns a
`TransportResponse` (status, headers, body `IO`), or raises `TransportError` (`timeout?` for an expired wait). It
must send each request once: no retries of its own, no redirects followed, every request that is not a GET on a
fresh connection that is never reused, and a connection whose answer was not read to the end closed. It should call
`request.progress!` whenever bytes move. Do not wrap Crystal's `HTTP::Client` for requests that are not GETs: its
`exec` sends a request again after a dropped connection. Do not give your client a total timeout either: it would
cut long uploads and downloads (the client already bounds each attempt). Host names are resolved by the system
before the client's timer runs, so a slow DNS lookup is not cut by `timeout`. The client bounds every attempt and every read itself, whatever the
transport does, and never closes a transport you passed in.

## Privacy

The key travels only in the `Authorization` header: never in a URL, and never in the string form of the client, a
request or an error. Errors never quote a request body or a checked address. The SDK writes nothing to stdout or
stderr and has no telemetry.

## Licence

MIT, see `LICENSE`.
