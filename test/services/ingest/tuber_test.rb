# frozen_string_literal: true

require "test_helper"

# The live-stats probes, against a fake connection: what they make of a tube
# tuber hasn't created, a key with no job, and a tuber that isn't there.
class Ingest::TuberTest < ActiveSupport::TestCase
  Stats = Struct.new(:current_jobs_ready, :current_jobs_reserved, :current_jobs_buried,
    :current_jobs_delayed, :longest_time_ready)
  IdpStats = Struct.new(:state)

  FakeTube = Struct.new(:jobs_stats, :idp) do
    def stats = jobs_stats || raise(::Tuber::NotFoundError.new("NOT_FOUND", "stats-tube"))

    def stats_idp(key) = idp[key] && IdpStats.new(idp[key])
  end

  test "queue_depths has how long the longest-waiting job has been ready" do
    tubes = Hash.new(FakeTube.new(nil, {}))
    tubes["spool.outbound"] = FakeTube.new(Stats.new(2, 1, 0, 3, 95), {})

    depths = with_connection(tubes) { Ingest::Tuber.queue_depths }

    assert_equal({ready: 2, reserved: 1, buried: 0, delayed: 3, longest_ready_seconds: 95}, depths["spool.outbound"])
    assert_equal({ready: 0, reserved: 0, buried: 0, delayed: 0, longest_ready_seconds: 0}, depths["spool.inbound"])
  end

  test "idp_states has nil for a key with no job" do
    tubes = {"spool.outbound" => FakeTube.new(nil, {"outbound-1" => "delayed"})}

    states = with_connection(tubes) { Ingest::Tuber.idp_states("spool.outbound", %w[outbound-1 outbound-2]) }

    assert_equal({"outbound-1" => "delayed", "outbound-2" => nil}, states)
  end

  test "idp_states is empty, not all nil, when tuber is down" do
    down = -> { raise ::Tuber::NotConnected, "down" }

    states = stubbing(Ingest::Tuber, :producer, down) { Ingest::Tuber.idp_states("spool.outbound", %w[outbound-1]) }

    assert_equal({}, states)
  end

  # Closing it, or making another, would cut off the threads using it.
  test "every thread keeps the one client, through a dropped connection" do
    client = DroppingClient.new
    made = 0

    stubbing(::Tuber, :new, ->(*) { ((made += 1) == 1) ? client : raise("made a second client") }) do
      Ingest::Tuber.put("spool.outbound", {id: 1})
      assert_equal [client] * 3, Array.new(3) { Thread.new { Ingest::Tuber.producer } }.map(&:value)
    end

    assert_equal [%({"id":1})], client.bodies
  end

  test "a put that can't reach tuber is tried twice, then raises" do
    client = DroppingClient.new(drops: 3)

    stubbing(::Tuber, :new, ->(*) { client }) do
      assert_raises(EOFError) { Ingest::Tuber.put("spool.outbound", {id: 1}) }
    end

    assert_equal 1, client.drops
  end

  # Loses the connection on its first puts, as the gem's client does when tuber
  # restarts, and then works. It has no #close.
  class DroppingClient
    attr_reader :bodies, :drops

    def initialize(drops: 1)
      @drops = drops
      @bodies = []
    end

    def tubes = {"spool.outbound" => self}

    def put(body, **)
      raise EOFError, "end of file reached" if (@drops -= 1) >= 0

      @bodies << body
    end
  end

  setup { Ingest::Tuber.instance_variable_set(:@producer, nil) }
  teardown { Ingest::Tuber.instance_variable_set(:@producer, nil) }

  private

  def with_connection(tubes, &block)
    connection = Struct.new(:tubes).new(tubes)
    stubbing(Ingest::Tuber, :producer, -> { connection }, &block)
  end
end
