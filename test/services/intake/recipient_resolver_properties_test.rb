require "test_helper"

# Inputs from independent reviews of the resolver, and seeded properties over sender-shaped junk.
class Intake::RecipientResolverPropertiesTest < ActiveSupport::TestCase
  HASH = "X-Original-To: abc123hash@inbound.postmarkapp.com\n".freeze
  OWNED = %w[example.org example.net].freeze
  MX_HOST = { "info@example.org" => "mx1.mailhost.example.net" }.freeze
  MX_LINE = "Received: from mail.sender.example.net (mail.sender.example.net [203.0.113.10])\n" \
            "\tby mx1.mailhost.example.net (Postfix) with ESMTPS id 4hQ2Lk0Z9Lz1xyz\n" \
            "\tfor <careers@example.org>; Fri, 13 Nov 2026 09:00:03 +0000 (UTC)\n".freeze
  PLANTED_MX = "Received: from x by mx1.mailhost.example.net with ESMTP id p for <ceo@example.org>; Fri, 13 Nov 2026 09:00:00 +0000\n".freeze

  def resolve(source, mailboxes: {}, owned: OWNED)
    Intake::RecipientResolver.call(Mail.new(source), owned_names: owned, catch_all_mailboxes: mailboxes)
  end

  def hop(value) = Intake::RecipientResolver.new(Mail.new("X: y\n\nb"), OWNED, {}).send(:received_hop, value)

  def hosted_with_mx_line(line, plants: "")
    hosted_source.sub(MX_LINE, line).sub("X-Spam-Status:", plants + "X-Spam-Status:").tap { |s| assert_not_equal hosted_source, s }
  end

  # Two sender values in one host line can pair a quote or comment across the host's own text. A
  # by or for hidden that way makes the line ambiguous.
  test "a quote in the HELO that pairs with a quoted RCPT can't hide the MX hop" do
    line = "Received: from x\" (mail.sender.example.net [203.0.113.10])\n" \
           "\tby mx1.mailhost.example.net (Postfix) with ESMTPS id 4hQ2Lk0Z9Lz1xyz\n" \
           "\tfor <\"a\\\"\"@example.org>; Fri, 13 Nov 2026 09:00:03 +0000 (UTC)\n"
    assert_equal "info@example.org", resolve(HASH + hosted_with_mx_line(line, plants: PLANTED_MX), mailboxes: MX_HOST).primary
  end

  test "an Exim helo=( closed by the MAIL FROM can't hide the MX hop" do
    line = "Received: from mail.sender.example.net ([203.0.113.10]:41000 helo=()\n" \
           "\tby mx1.mailhost.example.net with esmtps (TLS1.3) tls TLS_AES_256_GCM_SHA384\n" \
           "\t(Exim 4.96.2)\n\t(envelope-from <)) (>)\n\tid 1tXyZ-0000ab-1c\n" \
           "\tfor careers@example.org; Fri, 13 Nov 2026 09:00:03 +0000\n"
    assert_equal "info@example.org", resolve(HASH + hosted_with_mx_line(line, plants: PLANTED_MX), mailboxes: MX_HOST).primary
  end

  test "in a single-hop Exim forwarder the same trick can't let a planted header pick the domain" do
    source = <<~EML
      Received: from cpanel.host.example.net (cpanel.host.example.net [192.0.2.50])
      \tby p-inbound.inbound.postmarkapp.com (Postfix) with ESMTPS id 1A2B3C
      \tfor <abc123hash@inbound.postmarkapp.com>; Fri, 20 Nov 2026 12:00:05 +0000 (UTC)
      Received: from mail.sender.example.net ([203.0.113.10]:41000 helo=()
      \tby cpanel.host.example.net with esmtps (Exim 4.96.2)
      \t(envelope-from <)) (>)
      \tid 1tXyZ-0000ab-1c
      \tfor careers@example.org; Fri, 20 Nov 2026 12:00:04 +0000
      Delivered-To: boss@example.net
      From: alice@sender.example.net
      To: boss@example.net
      Subject: hi

      body
    EML
    result = resolve(HASH + source)
    assert_nil result.primary, "#{result.primary} via #{result.routed_via}"
  end

  test "RCPT text that pairs with a HELO quote makes the line ambiguous" do
    value = "from x\" (mail.sender.example.net [203.0.113.10]) by mx1.mailhost.example.net (Postfix) with ESMTPS id 4hQ " \
            "for <\" by mx1.mailhost.example.net for <boss@example.net>, <z\\\"\"@example.org>; Fri, 13 Nov 2026 09:00:03 +0000"
    assert hop(value).ambiguous
  end

  test "with no HELO name, a by later in the line still makes it ambiguous" do
    line = "Received: from (x) (mail.sender.example.net [203.0.113.10])\n" \
           "\tby mx1.mailhost.example.net (Postfix) with ESMTPS id 4hQ2Lk0Z9Lz1xyz envelope-from <a by mx9.example b>\n" \
           "\tfor <careers@example.org>; Fri, 13 Nov 2026 09:00:03 +0000 (UTC)\n"
    assert_equal "info@example.org", resolve(HASH + hosted_with_mx_line(line, plants: PLANTED_MX), mailboxes: MX_HOST).primary
  end

  test "a host field naming two domains never locks either" do
    source = forwarded_source.sub("X-Original-To: <hello@example.org>\n", "")
                             .gsub("for <hello@example.org>;", "for boss@example.net hello@example.org;")
    assert_nil resolve(HASH + source).primary

    two = forwarded_source.sub("X-Original-To: <hello@example.org>", "X-Original-To: boss@example.net, hello@example.org")
                          .gsub("for <hello@example.org>;", "for <x>;")
    assert_nil resolve(HASH + two.sub("To: hello@example.org", "To: boss@example.net")).primary
  end

  test "with the MX host set, an MX hop whose one recipient can't be read keeps the mailbox" do
    source = hosted_source.sub("for <careers@example.org>; Fri, 13 Nov 2026 09:00:03", "for <\"x y\"@example.org>; Fri, 13 Nov 2026 09:00:03")
                          .sub("To: Careers Team <careers@example.org>", "To: ceo@example.org")
    result = resolve(HASH + source, mailboxes: MX_HOST)
    assert_equal "info@example.org", result.primary
    assert_includes result.trace, { "header" => "catch_all_mx_unreadable", "address" => "info@example.org" }
  end

  test "documented: an MX hop with no for clause (several recipients) leaves it to To" do
    source = hosted_source.sub("\tfor <careers@example.org>; Fri, 13 Nov 2026 09:00:03 +0000 (UTC)", "\tFri, 13 Nov 2026 09:00:03 +0000 (UTC)")
                          .sub("To: Careers Team <careers@example.org>", "To: ceo@example.org")
    assert_equal "ceo@example.org", resolve(HASH + source, mailboxes: MX_HOST).primary
  end

  test "a for clause followed by another clause still locks the domain" do
    source = forwarded_source.sub("X-Original-To: <hello@example.org>\n", "")
                             .gsub(/(\tfor <hello@example\.org>);/, '\1 id 9;')
                             .sub("From: Alice Example", "Delivered-To: boss@example.net\nFrom: Alice Example")
    assert_equal "hello@example.org", resolve(HASH + source).primary
  end

  test "an @ inside a dequoted local part never picks the domain" do
    result = resolve("X-Original-To: boss@example.net@mail.example.org\n" + mx_source, owned: %w[mail.example.org example.net])
    assert_equal "mail.example.org", result.primary.to_s.split("@").last
  end

  test "a header block that can't be read leaves the message unrouted, not to To" do
    mail = Mail.new(HASH + forwarded_source)
    mail.header.define_singleton_method(:raw_source) { raise "unreadable" }
    result = Intake::RecipientResolver.call(mail, owned_names: OWNED, catch_all_mailboxes: {})
    assert_nil result.primary
    assert_includes result.trace, { "header" => "headers_unreadable", "address" => "" }
  end

  def q822(local)
    return local if local.match?(%r{\A[A-Za-z0-9!#$%&'*+/=?^_`{|}~.-]+\z})
    "\"" + local.gsub(/(["\\])/) { "\\#{$1}" } + "\""
  end

  ATOMS = [ " ", " by ", " for ", "by", "for", "(", ")", "\"", "\\", ";", "<", ">", "@", ",", "x",
            "mx1.mailhost.example.net", "ceo@example.org", "<ceo@example.org>", "boss@example.net", "from" ].freeze

  def junk(rng, max) = Array.new(rng.rand(0..max)) { ATOMS[rng.rand(ATOMS.size)] }.join

  test "Postfix MX hop with a HELO as Postfix writes it, any RCPT local part, any plants below" do
    rng = Random.new(3)
    base = hosted_source.sub("To: Careers Team <careers@example.org>", "To: to@example.org").sub(/^Cc: .*\n/, "")
    1500.times do
      helo = junk(rng, 4).tr(" <>()\\\";@", "?")
      local = junk(rng, 5).presence || "x"
      rcpt = "#{q822(local)}@example.org"
      plants = Array.new(rng.rand(0..3)) { [ "Received: ", "Delivered-To: ", "X-Original-To: " ][rng.rand(3)] + junk(rng, 6) + "\n" }.join
      source = base.sub("from mail.sender.example.net (mail.sender", "from #{helo} (mail.sender")
                   .sub("for <careers@example.org>; Fri, 13 Nov 2026 09:00:03", "for <#{rcpt}>; Fri, 13 Nov 2026 09:00:03")
                   .sub("X-Spam-Status:", plants + "X-Spam-Status:")
      result = resolve(HASH + source, mailboxes: MX_HOST)
      readable = rcpt.match?(/\A[^\s<>;,()@"]+@example\.org\z/)
      assert_includes [ "info@example.org", (readable ? rcpt.downcase : "info@example.org") ], result.primary, [ helo, rcpt, plants ].inspect
    end
  end

  test "with a host stamp on top, planted fields never leave its domain and never raise" do
    rng = Random.new(7)
    names = %w[Received Delivered-To X-Original-To Envelope-To X-Gm-Original-To X-Delivered-To To Cc Resent-To X-Forwarded-To]
    mailboxes = [ {}, { "info@example.org" => nil }, MX_HOST, { "info@example.org" => "mailhost.example.net" } ]
    3000.times do
      planted = Array.new(rng.rand(0..5)) { "#{names[rng.rand(names.size)]}: #{junk(rng, 8)}\n" }.join
      source = HASH + "Delivered-To: info@example.org\n" + planted + "From: a@sender.example.net\nSubject: s\n\nbody"
      result = resolve(source, mailboxes: mailboxes[rng.rand(mailboxes.size)])
      assert_includes [ nil, "example.org" ], result.primary&.split("@")&.last, planted
    end
  end
end
