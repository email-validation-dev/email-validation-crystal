require "http/headers"

module EmailValidation
  # One HTTP request as the client hands it to a `Transport`. Its string forms show the method and URL only: never
  # the headers (the key) or the body (addresses).
  class TransportRequest
    getter method : String
    # The full URL; it never holds the key or an address.
    getter url : String
    getter headers : HTTP::Headers
    # The whole body (the same bytes on every attempt), or nil.
    getter body : Bytes?
    # The attempt's bound: the whole attempt for a JSON call, an idle bound for a transfer (`transfer?`).
    getter timeout : Time::Span
    # The extra wait a write may block, and the wait for the answer after the last body byte, while the kernel's send
    # buffer drains: `timeout + drain` instead of `timeout`.
    getter drain : Time::Span

    @transfer : Bool
    @progress = Atomic(Int64).new(-1_i64)
    @start : Time::Instant
    @abort : Proc(Nil)? = nil
    @aborted = Atomic(Bool).new(false)

    def initialize(@method : String, @url : String, @headers : HTTP::Headers, @body : Bytes?, @timeout : Time::Span,
                   @transfer : Bool, @drain : Time::Span = Time::Span.zero)
      @start = Time.instant
    end

    # True for uploads of a file and results downloads: `timeout` is then an idle bound.
    def transfer? : Bool
      @transfer
    end

    # A transport calls this whenever bytes were sent or received; the client then bounds the attempt by idleness.
    def progress! : Nil
      @progress.set((Time.instant - @start).total_nanoseconds.to_i64)
    end

    # :nodoc:
    def last_progress : Time::Instant?
      ns = @progress.get
      ns < 0 ? nil : @start + ns.nanoseconds
    end

    # A transport may register how to abandon the attempt (close its socket); the client calls it when the attempt's
    # bound expires.
    def on_abort(&block : -> Nil) : Nil
      @abort = block
      block.call if @aborted.get
    end

    # :nodoc:
    def abort! : Nil
      return if @aborted.swap(true)
      @abort.try(&.call)
    rescue
      nil
    end

    def to_s(io : IO) : Nil
      io << "#<EmailValidation::TransportRequest " << method << " " << url << ">"
    end

    def inspect(io : IO) : Nil
      to_s(io)
    end
  end

  # The answer a `Transport` returns: status, headers and the body as an `IO` read by the client.
  class TransportResponse
    getter status : Int32
    getter headers : HTTP::Headers
    getter body : IO

    def initialize(@status : Int32, @headers : HTTP::Headers, @body : IO)
    end

    def close : Nil
      body.close
    rescue
      nil
    end

    def to_s(io : IO) : Nil
      io << "#<EmailValidation::TransportResponse " << status << ">"
    end

    def inspect(io : IO) : Nil
      to_s(io)
    end
  end

  # What a transport raises when no answer arrived: `timeout?` for an expired wait, else a connection failure.
  class TransportError < Exception
    getter? timeout : Bool

    def initialize(message : String, @timeout : Bool = false, cause : Exception? = nil)
      super(message, cause)
    end
  end

  # The seam between the client and the HTTP stack. A transport sends one request, once: it never retries by
  # itself, never follows a redirect, sends every request that is not a GET on a fresh connection that is never
  # reused, and closes a connection whose answer it did not read to the end.
  abstract class Transport
    abstract def send(request : TransportRequest) : TransportResponse

    def close : Nil
    end
  end
end
