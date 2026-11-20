require "test_helper"

class BlockedSenderTest < ActiveSupport::TestCase
  test "full addresses match exactly ignoring case and surrounding whitespace" do
    sender = BlockedSender.create!(pattern: " Spam@Example.NET ", note: "Unwanted mail")
    assert_equal "spam@example.net", sender.pattern
    assert BlockedSender.blocks?(" SPAM@EXAMPLE.NET ")
    assert_not BlockedSender.blocks?("other@example.net")
    assert_not BlockedSender.blocks?("spam@sub.example.net")
    assert_not BlockedSender.new(pattern: "SPAM@example.net").valid?
  end

  test "bare domains match any address at exactly that domain" do
    BlockedSender.create!(pattern: "EXAMPLE.NET")
    assert BlockedSender.blocks?("one@example.net")
    assert BlockedSender.blocks?("TWO@EXAMPLE.NET")
    assert_not BlockedSender.blocks?("one@sub.example.net")
    assert_not BlockedSender.blocks?("one@example.org")
    assert_not BlockedSender.blocks?("example.net")
    assert_not BlockedSender.blocks?(nil)
  end

  test "an address's form can't hide it from a block" do
    BlockedSender.create!(pattern: "boss@blocked.example")
    BlockedSender.create!(pattern: "sender.example.net")
    [ "<@relay.example:boss@blocked.example>", "boss@blocked.example.", "boss+x@blocked.example",
      '"x@y"@sender.example.net', "x\\@y@sender.example.net", "<alice@sender.example.net>",
      '"boss"@blocked.example', "boss@blocked.example..", "boss@blocked\u200B.example", "<@a:@b:boss@blocked.example>",
      "<@a,@b:boss@blocked.example>" ].each do |address|
      assert BlockedSender.blocks?(address), address
    end
    assert BlockedSender.blocks?([ "fine@example.org", "alice@sender.example.net" ])
    assert_not BlockedSender.blocks?("boss@blocked.example.org", "boss@sub.blocked.example", "", nil)
  end

  test "rejects empty and malformed patterns" do
    [ nil, "", " ", "@example.net", "one@@example.net", "https://example.net", "a b@example.net", "example.net/path" ].each do |pattern|
      assert_not BlockedSender.new(pattern: pattern).valid?, pattern.inspect
    end
  end

  test "removing a block permits future mail" do
    sender = BlockedSender.create!(pattern: "example.net")
    sender.destroy!
    assert_not BlockedSender.blocks?("sender@example.net")
  end
end
