require "test_helper"
require "capybara/selenium/driver"

# Between tests Capybara 3.40 clears cookies and local storage with one CDP
# call for every origin at once — Storage.clearDataForOrigin, origin "*".
# Chrome 158 refuses the wildcard ("invalid argument: * is not a valid URL"),
# so every test's teardown raised, and what it meant to clear leaked into the
# next test. The tests only ever use the one origin, the app server's, so
# clear that. Remove once a Capybara release stops sending "*".
module ClearStorageForTheAppOrigin
  private

  def execute_cdp(cmd, params = {})
    if cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"
      params = params.merge(origin: Capybara.current_session.server.base_url)
    end
    super
  end
end
Capybara::Selenium::Driver::ChromeDriver.prepend(ClearStorageForTheAppOrigin)

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  driven_by :selenium, using: :headless_chrome, screen_size: [1280, 900]
end
