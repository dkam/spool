# frozen_string_literal: true

require "test_helper"
require "rake"

class NtfyRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("ntfy:test")
  end

  test "sends a test push" do
    sent = []
    client = Struct.new(:sent) { def publish(text, title:) = sent << [title, text] }.new(sent)

    with_env("SPOOL_NTFY_URL" => "https://ntfy.example.com/topic") do
      stubbing(Ntfy, :from_env, -> { client }) { assert_output(/Sent/) { run_task } }
    end

    assert_equal "Spool", sent.sole.first
  end

  test "says so when there is no topic" do
    with_env("SPOOL_NTFY_URL" => nil) do
      assert_raises(SystemExit) { assert_output(nil, /SPOOL_NTFY_URL is not set/) { run_task } }
    end
  end

  test "says why when ntfy refuses it" do
    with_env("SPOOL_NTFY_URL" => "https://ntfy.example.com/topic") do
      stubbing(Ntfy, :from_env, -> { raise Ntfy::Rejected, "ntfy answered 403" }) do
        assert_raises(SystemExit) { assert_output(nil, /Not sent: ntfy answered 403/) { run_task } }
      end
    end
  end

  private

  def run_task
    Rake::Task["ntfy:test"].reenable
    Rake::Task["ntfy:test"].invoke
  end
end
