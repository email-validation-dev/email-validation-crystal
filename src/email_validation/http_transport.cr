require "socket"
require "openssl"
require "uri"
require "http/headers"
require "http/content"

module EmailValidation
  # The built-in transport: a small HTTP/1.1 client on the standard library's sockets and OpenSSL. Every request goes
  # on a fresh connection (`Connection: close`), so nothing is ever sent twice; TLS verifies the peer against the
  # system's CA store and checks the host name; redirects are returned, never followed.
  class HTTPTransport < Transport
    SLICE    = 64 * 1024
    MAX_HEAD = 64 * 1024

    def initialize(@tls : OpenSSL::SSL::Context::Client = OpenSSL::SSL::Context::Client.new)
    end

    def send(request : TransportRequest) : TransportResponse
      uri = URI.parse(request.url)
      https = uri.scheme == "https"
      host = uri.hostname || raise TransportError.new("no host")
      port = uri.port || (https ? 443 : 80)
      tcp = begin
        TCPSocket.new(host, port, connect_timeout: request.timeout)
      rescue ex : IO::TimeoutError
        raise TransportError.new("connect timed out", timeout: true, cause: ex)
      rescue ex : Socket::Error | IO::Error
        raise TransportError.new("connection failed", cause: ex)
      end
      request.on_abort { tcp.close rescue nil }
      begin
        exchange(request, uri, https, host, tcp)
      rescue ex : TransportError
        tcp.close rescue nil
        raise ex
      rescue ex : IO::TimeoutError
        tcp.close rescue nil
        raise TransportError.new("timed out", timeout: true, cause: ex)
      rescue ex : IO::Error | Socket::Error | OpenSSL::Error
        tcp.close rescue nil
        raise TransportError.new("connection failed", cause: ex)
      end
    end

    private def exchange(request, uri, https, host, tcp) : TransportResponse
      tcp.sync = false
      tcp.read_timeout = request.timeout
      tcp.write_timeout = request.timeout + request.drain
      io = if https
             OpenSSL::SSL::Socket::Client.new(tcp, context: @tls, sync_close: true, hostname: host)
           else
             tcp
           end
      request.progress!
      write_head(io, request, uri)
      if body = request.body
        offset = 0
        while offset < body.size
          n = Math.min(SLICE, body.size - offset)
          io.write(body[offset, n])
          io.flush
          offset += n
          request.progress!
        end
      end
      io.flush
      request.progress!
      # the wait for the answer after the last byte gets the drain allowance; the body then reads idle-bounded
      tcp.read_timeout = request.timeout + request.drain
      status, headers = read_head(io)
      # interim answers (100 Continue, 103 Early Hints) come before the final one
      while (100..199).includes?(status) && status != 101
        status, headers = read_head(io)
      end
      tcp.read_timeout = request.timeout
      request.progress!
      TransportResponse.new(status, headers, body_io(io, request.method, status, headers))
    end

    private def write_head(io, request, uri) : Nil
      target = uri.request_target
      io << request.method << ' ' << target << " HTTP/1.1\r\n"
      io << "Host: " << uri.host
      io << ':' << uri.port if uri.port
      io << "\r\n"
      request.headers.each do |name, values|
        next if name.compare("host", case_insensitive: true) == 0
        next if name.compare("content-length", case_insensitive: true) == 0
        next if name.compare("connection", case_insensitive: true) == 0
        io << name << ": " << values.join(", ") << "\r\n"
      end
      if body = request.body
        io << "Content-Length: " << body.size << "\r\n"
      elsif request.method != "GET"
        io << "Content-Length: 0\r\n"
      end
      io << "Connection: close\r\n\r\n"
    end

    private def read_head(io) : {Int32, HTTP::Headers}
      total = 0
      line = read_line(io, pointerof(total))
      m = line.match(/\AHTTP\/1\.[01] (\d{3})(?: .*)?\z/) || raise TransportError.new("malformed status line")
      headers = HTTP::Headers.new
      loop do
        l = read_line(io, pointerof(total))
        break if l.empty?
        name, sep, value = l.partition(':')
        raise TransportError.new("malformed header") if sep.empty? || name.empty?
        headers.add(name, value.strip)
      end
      {m[1].to_i, headers}
    end

    private def read_line(io, total : Int32*) : String
      line = io.gets(MAX_HEAD, chomp: true) || raise TransportError.new("connection closed before the answer")
      total.value += line.bytesize + 2
      raise TransportError.new("answer head too large") if total.value > MAX_HEAD
      line
    end

    private def body_io(io, method, status, headers) : IO
      if method == "HEAD" || status == 204 || status == 304 || (100..199).includes?(status)
        return ClosingIO.new(IO::Sized.new(io, 0), io)
      end
      if (te = headers["Transfer-Encoding"]?) && te.downcase.includes?("chunked")
        ClosingIO.new(HTTP::ChunkedContent.new(io), io)
      elsif cl = headers["Content-Length"]?
        size = cl.strip.to_u64? || raise TransportError.new("malformed Content-Length")
        ClosingIO.new(ExactIO.new(io, size), io)
      else
        ClosingIO.new(io, io)
      end
    end

    # A body of a known length: a connection that ends before it is a failure, never a shorter body.
    private class ExactIO < IO
      def initialize(@inner : IO, @remaining : UInt64)
      end

      def read(slice : Bytes) : Int32
        return 0 if @remaining == 0 || slice.empty?
        n = @inner.read(slice[0, Math.min(slice.size.to_u64, @remaining).to_i32])
        raise IO::EOFError.new("connection closed before the body ended") if n == 0
        @remaining -= n
        n
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("read-only")
      end
    end

    # A body that closes its connection when closed.
    private class ClosingIO < IO
      @closed = false

      def initialize(@inner : IO, @conn : IO)
      end

      def closed? : Bool
        @closed
      end

      def read(slice : Bytes) : Int32
        @inner.read(slice)
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("read-only")
      end

      def close : Nil
        return if closed?
        @closed = true
        @conn.close rescue nil
      end
    end
  end
end
