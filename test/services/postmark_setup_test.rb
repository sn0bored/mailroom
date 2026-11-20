require "test_helper"

class PostmarkSetupTest < ActiveSupport::TestCase
  class FakeClient
    attr_reader :updates
    def initialize = @updates = []
    def update_server_info(attrs) = @updates << attrs
    def server_info = { id: 42, name: "Mailroom", inbound_hash: "abc123hash" }
  end

  test "configure points the webhook at us and stores the inbound hash" do
    client = FakeClient.new
    result = PostmarkSetup.new(token: "t", client: client).configure!(public_host: "mailroom.example.org", password: "pw")
    assert_equal "https://actionmailbox:pw@mailroom.example.org/rails/action_mailbox/postmark/inbound_emails", client.updates.first[:inbound_hook_url]
    assert client.updates.first[:raw_email_enabled]
    assert_equal 15.0, client.updates.first[:inbound_spam_threshold]
    assert_equal "abc123hash@inbound.postmarkapp.com", result[:inbound_address]
    assert_equal "42", Setting.get("postmark_server_id")
  end

  test "configure sends the saved inbound spam threshold as a float" do
    Setting.set("inbound_spam_threshold", "12.5")
    client = FakeClient.new
    PostmarkSetup.new(token: "t", client: client).configure!(public_host: "mailroom.example.org", password: "pw")
    assert_equal 12.5, client.updates.first[:inbound_spam_threshold]
    assert_instance_of Float, client.updates.first[:inbound_spam_threshold]
  end

  test "configure refuses to run without the pieces it needs" do
    assert_raises(ArgumentError) { PostmarkSetup.new(token: nil).configure!(public_host: "h", password: "p") }
    assert_raises(ArgumentError) { PostmarkSetup.new(token: "t", client: FakeClient.new).configure!(public_host: nil, password: "p") }
  end

  test "configure turns Postmark's bad-token error into a setup error that names the setting" do
    client = FakeClient.new
    def client.update_server_info(_) = raise(Postmark::InvalidApiKeyError.new(401, "{}", {}))
    error = assert_raises(PostmarkSetup::SetupError) do
      PostmarkSetup.new(token: "wrong", client: client).configure!(public_host: "mailroom.example.org", password: "pw")
    end
    assert_includes error.message, "POSTMARK_SERVER_TOKEN"
    assert_includes error.message, "not the account token"
  end

  test "retry_failed does not read a refused listing as nothing failed" do
    bad_token = ->(_method, _path) { { "ErrorCode" => 10, "Message" => "Request does not contain a valid Server token." } }
    error = assert_raises(PostmarkSetup::SetupError) { PostmarkSetup.new(token: "wrong", http: bad_token).retry_failed! }
    assert_equal PostmarkSetup::BAD_TOKEN, error.message

    other = ->(_method, _path) { { "ErrorCode" => 1, "Message" => "Something else." } }
    error = assert_raises(PostmarkSetup::SetupError) { PostmarkSetup.new(token: "t", http: other).retry_failed! }
    assert_includes error.message, "Something else"
  end

  test "retry_failed asks Postmark for each parked message" do
    calls = []
    http = lambda do |method, path|
      calls << [ method, path ]
      method == :get ? { "InboundMessages" => [ { "MessageID" => "m1" }, { "MessageID" => "m2" } ] } : { "ErrorCode" => 0 }
    end
    result = PostmarkSetup.new(token: "t", http: http).retry_failed!
    assert_equal({ failed: 2, retried: 2 }, result)
    assert_includes calls, [ :put, "/messages/inbound/m1/retry" ]
  end
end
