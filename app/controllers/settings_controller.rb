# Settings for the signed-in agent: the MCP token (docs/mcp.md) and the ntfy
# topic their pushes go to (docs/notifications.md).
class SettingsController < ApplicationController
  def show
    @mcp_token = current_agent.mcp_token
    @push_topic = PushTopic.for(current_agent)

    # Present only on the request straight after issuing — see
    # Settings::McpTokensController#create. The page that shows it is never
    # cached, so Back can't bring it back either.
    @issued_token = flash[:mcp_token]
  end
end
