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

  private

  def with_connection(tubes, &block)
    connection = Struct.new(:tubes).new(tubes)
    stubbing(Ingest::Tuber, :producer, -> { connection }, &block)
  end
end
