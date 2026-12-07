# frozen_string_literal: true

module BGP
  # ノンブロッキングソケットに送信バッファを付けた薄いラッパー。Sessionのtransportになる
  class Connection
    attr_reader :io
    attr_accessor :session

    def initialize(io)
      @io = io
      @out = ''.b
      @closing = false
      @closed = false
    end

    def write(bytes)
      @out << bytes unless @closed
    end

    # 送信バッファを吐き出してから閉じる(NOTIFICATIONを届けるため)
    def close
      @closing = true
    end

    def want_write? = !@closed && !@out.empty?
    def finished? = @closed || (@closing && @out.empty?)
    def closed? = @closed

    def flush
      return if @closed || @out.empty?

      n = @io.write_nonblock(@out, exception: false)
      @out = @out.byteslice(n..) || ''.b if n.is_a?(Integer)
    rescue IOError, SystemCallError
      @out = ''.b
      @closing = true
    end

    def read_nonblock
      @io.read_nonblock(65_536, exception: false)
    rescue IOError, SystemCallError
      nil
    end

    def hard_close
      return if @closed

      @closed = true
      @io.close unless @io.closed?
    rescue IOError
      nil
    end
  end
end
