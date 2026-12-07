# frozen_string_literal: true

require 'minitest/autorun'
require 'logger'
require_relative '../lib/bgp'

module TestHelper
  def null_logger
    Logger.new(ENV['BGP_TEST_LOG'] ? $stderr : File::NULL, level: :debug)
  end

  def attrs(as_path: [65001], next_hop: '192.0.2.1', **kw)
    BGP::PathAttributes.new(origin: BGP::Origin::IGP, as_path: [[BGP::Segment::AS_SEQUENCE, as_path]],
                            next_hop: next_hop, **kw)
  end

  def pfx(str) = BGP::Prefix.parse(str)

  def wait_until(timeout: 10, interval: 0.05, message: 'condition not met')
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if yield
      flunk(message) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep interval
    end
  end
end

# Sessionの単体テスト用。送ったバイト列を溜めるだけ
class FakeTransport
  attr_reader :sent, :closed

  def initialize
    @sent = []
    @closed = false
  end

  def write(bytes) = @sent << bytes
  def close = @closed = true

  def messages(four_octet: true)
    framer = BGP::Framer.new
    @sent.each { |b| framer << b }
    out = []
    framer.each_message { |t, body| out << BGP::Message.decode(t, body, four_octet: four_octet) }
    out
  end
end
