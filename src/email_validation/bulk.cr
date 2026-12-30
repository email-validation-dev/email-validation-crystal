require "json"
require "random/secure"

module EmailValidation
  # Bulk jobs: `client.bulk.create(...)`, `get`, `start`, `cancel`, `wait`, `results` and `download`.
  struct Bulk
    JOB_ID = /\Ajob_[0-9A-Za-z]{22}\z/

    # A file body: its contents (`Bytes` or `String`, never a path), a `Path` to read, or an `IO` read to the end.
    alias FileInput = Bytes | String | Path | IO

    def initialize(@client : Client)
    end

    # Creates a job from exactly one of `emails` (sent as JSON) or `file` (sent as is, `text/csv` or `text/plain`).
    #
    # Sent with an `Idempotency-Key`, the same on every attempt of this call, so a retry after a lost answer makes no
    # second job. `idempotency_key` sets your own (1 to 255 visible ASCII characters, no personal data), the same each
    # time you send the same list, such as the SHA-256 of the file: within 24 hours the API answers with the first job
    # and charges nothing again. Without it every call sends a new random key, which protects only that call's own
    # retries: an upload that still ends without an answer (`timeout`, `connection_error`) may have created the job, so
    # look under Bulk lists in the dashboard before creating it again.
    def create(emails : Array(String)? = nil, file : FileInput? = nil, content_type : String = "text/csv",
               column : Int32 | String | Nil = nil, has_header : Bool? = nil, start : Bool? = nil,
               webhook_endpoint_id : String? = nil, idempotency_key : String? = nil) : BulkJob
      raise ArgumentError.new("pass exactly one of emails or file") if emails.nil? == file.nil?
      unless content_type == "text/csv" || content_type == "text/plain"
        raise ArgumentError.new("content_type must be text/csv or text/plain")
      end
      key = list_key(idempotency_key)
      query = [] of {String, String}
      query << {"column", column.to_s} unless column.nil?
      query << {"has_header", has_header.to_s} unless has_header.nil?
      query << {"start", start.to_s} unless start.nil?
      query << {"webhook_endpoint_id", webhook_endpoint_id} if webhook_endpoint_id
      if emails
        body = JSON.build { |j| j.object { j.field "emails", emails } }.to_slice
        return @client.json_call(BulkJob, "POST", "/v1/bulk", query, body, key)
      end
      body = case f = file
             when Bytes  then f
             when String then f.to_slice
             when Path   then File.open(f, "rb") { |io| read_all(io) }
             when IO     then read_all(f)
             else             raise ArgumentError.new("file must be Bytes, String, Path or IO")
             end
      resp, data = @client.execute("POST", "/v1/bulk", query, body, content_type, "application/json", nil, true,
        idempotency_key: key)
      Client.decode(BulkJob, data || Bytes.empty, resp)
    end

    def get(job_id : String) : BulkJob
      @client.json_call(BulkJob, "GET", "/v1/bulk/#{check(job_id)}")
    end

    # Starts a job created with `start: false`.
    def start(job_id : String) : BulkJob
      @client.json_call(BulkJob, "POST", "/v1/bulk/#{check(job_id)}/start")
    end

    def cancel(job_id : String) : BulkJob
      @client.json_call(BulkJob, "DELETE", "/v1/bulk/#{check(job_id)}")
    end

    # Polls the job every `interval` (default 5 s, at least 1 s) until it is terminal, or `ready` with an
    # `error_code` (its start was refused). Past `timeout`: `ConnectionError` `timeout`. Call `start` first for a job
    # created with `start: false`.
    def wait(job_id : String, interval : Time::Span? = nil, timeout : Time::Span? = nil,
             on_progress : Proc(BulkJob, Nil)? = nil) : BulkJob
      check(job_id)
      every = interval || 5.seconds
      every = 1.second if every < 1.second
      deadline = timeout.try { |t| @client.elapsed + t }
      loop do
        job = get(job_id)
        on_progress.try(&.call(job))
        return job if job.terminal?
        return job if job.status == "ready" && !job.error_code.to_s.empty?
        if (d = deadline) && @client.elapsed + every > d
          # the status only when it is one of ours: the answer could quote the key
          state = BULK_JOB_STATUSES.includes?(job.status) ? job.status : "in an unknown state"
          raise ConnectionError.new("Bulk job #{job_id} is still #{state}.", 0, "timeout")
        end
        @client.sleep_for(every)
      end
    end

    # The results CSV, whole. `filter`: "all", one status, or a non-empty list of statuses. With `range` the answer
    # must be a part (206), else `InvalidRequestError`.
    def results(job_id : String, filter : String | Array(String) | Nil = nil, columns : String? = nil,
                escape_formulas : Bool? = nil, range : String? = nil) : Bytes
      results(job_id, filter, columns, escape_formulas, range) { |io| read_all(io) }
    end

    # Streams the results CSV: yields an `IO` whose every read waits at most the client's `timeout`, then closes it.
    def results(job_id : String, filter : String | Array(String) | Nil = nil, columns : String? = nil,
                escape_formulas : Bool? = nil, range : String? = nil, & : IO -> T) : T forall T
      resp = open_results(job_id, filter, columns, escape_formulas, range)
      if range && resp.status != 206
        resp.close # never read: it can be the whole file
        raise InvalidRequestError.new(Errors::MSG_RANGE_REFUSED, resp.status, "invalid_request",
          resp.headers["X-Request-Id"]?)
      end
      reader = @client.reader(resp)
      begin
        yield reader
      ensure
        reader.close
      end
    end

    # Downloads the results into `path`. The bytes go to `<path>.<job_id>.<shape>.part` first, then the part is
    # moved onto `path` (keeping the permission bits of a file already there; a symbolic link at `path` is followed).
    # With `resume`, a part file left by an interrupted call of the same job and shape is continued. Returns the size
    # of `path`. Run one download per destination at a time. The part file is never opened through a link: a link or
    # other non-file at its name is a `File::Error` before any request, and only this user's own part file with one
    # name is continued (`PartFile`).
    def download(job_id : String, path : Path | String, filter : String | Array(String) | Nil = nil,
                 columns : String? = nil, escape_formulas : Bool? = nil, resume : Bool = true) : Int64
      check(job_id)
      filter_param(filter)
      dest = settle(Path.new(path))
      shape = shape_key(filter, columns, escape_formulas)
      part = "#{dest}.#{job_id}.#{shape}.part"
      can_resume = resumable?(filter, columns, escape_formulas)
      # before any request: a link or other non-file at the part's name is refused (and left there), never followed
      found = PartFile.find(part)
      continued = found if found && resume && can_resume && found.size > 0 && found.continuable
      begin
        length, id = fetch(job_id, part, continued, filter, columns, escape_formulas)
        # on failure the complete part stays (resumable shapes): the next call moves it after one request
        PartFile.move(part, id, dest)
        length
      rescue ex
        File.delete?(part) unless can_resume
        raise ex
      end
    end

    # Fetches the results into the part file: appended to the part `continued` checked before the request, or written
    # into a new one. Returns the part's length and identity.
    private def fetch(job_id, part, continued : PartFile::Found?, filter, columns, escape_formulas) : {Int64, PartFile::Id}
      unless continued
        resp = open_results(job_id, filter, columns, escape_formulas, nil)
        return write_new(resp, part)
      end
      size = continued.size
      resp = open_results(job_id, filter, columns, escape_formulas, "bytes=#{size}-", [416])
      case resp.status
      when 206
        total = content_range_total(resp.headers["Content-Range"]?, size)
        unless total
          resp.close
          raise part_mismatch(resp)
        end
        # the very file checked before the request (never a link put there meanwhile)
        file = begin
          PartFile.open_append(part, continued.id, size)
        rescue ex
          resp.close
          raise ex
        end
        write_body(resp, file)
        length = PartFile.checked(part, continued.id)
        raise part_mismatch(resp) unless length == total
        {length, continued.id}
      when 416
        resp.close
        unless resp.headers["Content-Range"]? == "bytes */#{size}"
          File.delete?(part)
          raise @client.error_from(resp, Bytes.empty)
        end
        {size, continued.id} # already complete
      else
        # the whole file answering a resume: a new part file from byte 0, nothing appended
        write_new(resp, part)
      end
    end

    # Writes the body into a new part file of this call's own.
    private def write_new(resp : TransportResponse, part : String) : {Int64, PartFile::Id}
      file, id = begin
        PartFile.create(part)
      rescue ex
        resp.close
        raise ex
      end
      write_body(resp, file)
      {PartFile.checked(part, id), id}
    end

    private def open_results(job_id, filter, columns, escape_formulas, range, pass = [] of Int32) : TransportResponse
      check(job_id)
      query = [] of {String, String}
      if f = filter_param(filter)
        query << {"filter", f}
      end
      query << {"columns", columns} if columns
      query << {"escape_formulas", escape_formulas.to_s} unless escape_formulas.nil?
      resp, _ = @client.execute("GET", "/v1/bulk/#{job_id}/results", query, nil, nil, "text/csv", range, true, pass)
      resp
    end

    # Copies the body into `file` and closes both.
    private def write_body(resp : TransportResponse, file : IO) : Nil
      reader = @client.reader(resp)
      begin
        IO.copy(reader, file)
      ensure
        begin
          file.close
        ensure
          reader.close
        end
      end
    end

    private def part_mismatch(resp : TransportResponse) : Error
      Error.new(Errors::MSG_PART_MISMATCH, resp.status, "unexpected_response", resp.headers["X-Request-Id"]?)
    end

    # The total of `bytes <start>-<last>/<total>` when `start` is the part's size, else nil.
    private def content_range_total(value : String?, size : Int64) : Int64?
      m = value.try(&.match(/\Abytes ([0-9]+)-([0-9]+)\/([0-9]+)\z/)) || return nil
      start, last, total = m[1].to_i64?, m[2].to_i64?, m[3].to_i64?
      return nil unless start && last && total
      return nil unless start == size && last >= start && total > last
      total
    end

    # The destination: a symbolic link resolved in full; anything there but a regular file is refused.
    private def settle(path : Path) : String
      dest = File.symlink?(path) ? File.realpath(path) : path.to_s
      if File.exists?(dest) && !File.file?(dest)
        raise File::Error.new("Not a regular file", file: dest)
      end
      dest
    end

    private def shape_key(filter, columns, escape_formulas) : String
      f = case filter
          when Nil    then "all"
          when String then filter
          else             filter.join('+')
          end
      c = columns.nil? || columns == "original" ? "original" : "email_only"
      e = escape_formulas == false ? "raw" : "escaped"
      "#{f}-#{c}-#{e}"
    end

    # Of the single statuses the API serves only these in parts: catch_all and disposable share one stored file, so
    # either alone is answered with the whole file, built on the fly.
    RANGED_STATUSES = {"valid", "invalid", "unknown"}

    private def resumable?(filter, columns, escape_formulas) : Bool
      return false unless columns.nil? || columns == "original"
      case filter
      when Nil    then true
      when String then filter == "all" || (RANGED_STATUSES.includes?(filter) && escape_formulas == false)
      else             filter.size == 1 && RANGED_STATUSES.includes?(filter.first) && escape_formulas == false
      end
    end

    private def filter_param(filter : String | Array(String) | Nil) : String?
      case filter
      when Nil
        nil
      when String
        raise ArgumentError.new("filter must be \"all\" or a status") unless BULK_RESULTS_FILTERS.includes?(filter)
        filter
      else
        if filter.empty? || !filter.all? { |s| STATUSES.includes?(s) }
          raise ArgumentError.new("filter must be a non-empty list of statuses")
        end
        filter.join(',')
      end
    end

    # The caller's `Idempotency-Key`, checked, or a new random one for this call.
    private def list_key(given : String?) : String
      return Random::Secure.hex(16) if given.nil?
      unless given.bytesize.in?(1..255) && given.each_byte.all? { |b| 0x21 <= b <= 0x7E }
        raise ArgumentError.new("idempotency_key must be 1 to 255 visible ASCII characters without spaces")
      end
      given
    end

    private def check(job_id : String) : String
      unless job_id.valid_encoding? && job_id.matches?(JOB_ID)
        raise InvalidRequestError.new(Errors::MSG_BAD_JOB_ID, 0, "invalid_request")
      end
      job_id
    end

    private def read_all(io : IO) : Bytes
      buf = IO::Memory.new
      IO.copy(io, buf)
      buf.to_slice
    end
  end
end
