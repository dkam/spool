# The signed-in agent's ntfy topic: saving it, trying it and turning it off.
# See docs/notifications.md.
class Settings::PushTopicsController < ApplicationController
  def update
    @push_topic = PushTopic.for(current_agent)

    if @push_topic.update_from_form(**topic_params)
      redirect_to settings_path, status: :see_other, notice: "Topic saved. Send a test to check it."
    else
      @mcp_token = current_agent.mcp_token
      render "settings/show", status: :unprocessable_content
    end
  end

  # Sent from here rather than queued, so that the page can say what ntfy
  # answered. Ntfy::TIMEOUT bounds the wait.
  def test
    topic = PushTopic.for(current_agent)
    return redirect_to(settings_path, status: :see_other, alert: "Save a topic first.") unless topic.persisted?

    topic.publish("Test from Spool. A new message will look like this.", title: "Spool", click: root_url)
    redirect_to settings_path, status: :see_other, notice: "Test sent. It should be on your phone in a moment."
  rescue Ntfy::Error => e
    redirect_to settings_path, status: :see_other, alert: "The test wasn't sent: #{e.message}."
  end

  def destroy
    PushTopic.where(agent: current_agent).delete_all
    redirect_to settings_path, status: :see_other, notice: "Notifications are off. Spool has forgotten the topic."
  end

  private

  def topic_params
    given = params.expect(push_topic: %i[url token])
    {url: given[:url], token: given[:token]}
  end
end
