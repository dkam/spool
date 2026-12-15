# frozen_string_literal: true

require "test_helper"
require_relative "../../support/fake_tuber_job"

# The loop every consumer shares. Subclasses' own handling of a job is tested
# with each of them.
class Ingest::TubeConsumerTest < ActiveSupport::TestCase
  # A ::Tuber client holding one batch. Records what keep_alive was asked for,
  # and whether the batch ran inside it.
  class FakeClient
    attr_reader :kept_alive, :holding

    def initialize(jobs) = @batch = jobs

    def tubes = self

    def jobs = self

    def reserve_batch(_count, _timeout) = @batch

    def keep_alive(every:, max:)
      @kept_alive = {every:, max:}
      @holding = true
      yield
    ensure
      @holding = false
    end
  end

  class RecordingConsumer < Ingest::TubeConsumer
    attr_reader :held_during_batch

    def initialize(client)
      super(tube: "test")
      @client = client
    end

    private

    def process_batch(jobs)
      @held_during_batch = @client.holding
      jobs.each { |job| safe_finalize(job, :ok) }
    end
  end

  test "a batch runs with its jobs kept alive, for a limited time" do
    job = FakeTuberJob.new({})
    client = FakeClient.new([job])
    consumer = RecordingConsumer.new(client)

    consumer.process_one_batch

    assert consumer.held_during_batch
    assert_equal :deleted, job.outcome
    assert_equal({every: Ingest::TubeConsumer::TOUCH_INTERVAL, max: Ingest::TubeConsumer::MAX_HOLD}, client.kept_alive)
  end

  test "an empty reserve starts no heartbeat" do
    client = FakeClient.new([])

    RecordingConsumer.new(client).process_one_batch

    assert_nil client.kept_alive
  end

  # The gem's rule: a touch can be late, and a job whose TTR runs out between
  # two of them is handed to another worker while this one is still on it.
  test "the TTR is at least three touches long" do
    assert_operator Ingest::Tuber::DEFAULT_TTR, :>=, 3 * Ingest::TubeConsumer::TOUCH_INTERVAL
  end
end
