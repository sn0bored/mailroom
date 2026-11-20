module Intake
  # Works out which of our addresses a message was really sent to.
  #
  # With registrar catch-all forwarding the SMTP envelope recipient at the provider is the
  # provider's own inbound address, and the Rails Postmark ingress prepends that as
  # X-Original-To. The registrar's forwarder leaves its own X-Original-To and
  # "Received: ... for <addr>" lines behind. So: ignore the provider's address, keep only domains
  # we own, and prefer envelope-type headers over To/Cc.
  #
  # Envelope headers are read from the top of the message down. Every hop prepends, so the top was
  # written last, by the hops nearest us; anything the sender wrote sits below the first hop that
  # received it. The first field from the top that names an owned domain locks the domain, even when
  # its local part can't be read, so a Delivered-To the sender planted can't beat the ingress's or
  # the forwarder's own headers and move mail to another domain. When no host field names one,
  # To/Cc decide, which the sender wrote.
  #
  # A domain that keeps a hosted catch-all mailbox and auto-forwards it here is different: the
  # host stamps that mailbox on everything (Delivered-To, its last Received hop), so every message
  # first resolves to it. When a domain names that mailbox, look past it on the same domain.
  class RecipientResolver
    ENVELOPE_HEADERS = %w[Delivered-To X-Original-To X-Forwarded-To Envelope-To X-Envelope-To].freeze
    ADDRESS_HEADERS = %w[To Cc Resent-To].freeze
    # Headers a receiving host writes with the recipient it saw before its own aliasing: Postfix
    # X-Original-To, Google X-Gm-Original-To, Fastmail X-Delivered-To, Exim Envelope-To, and an
    # earlier hop's Delivered-To. Read only to look past a catch-all mailbox. Not X-Forwarded-To or
    # X-Sieve-Redirected-From: those name the forwarding mailbox or its destination, never the
    # original recipient.
    ORIGINAL_RECIPIENT_HEADERS = %w[X-Original-To X-Gm-Original-To X-Delivered-To Envelope-To X-Envelope-To Delivered-To].freeze
    ADDRESS = /[A-Z0-9._%+'-]+@[A-Z0-9.-]+\.[A-Z]{2,}/i
    # Envelope headers and for clauses carry whatever local part the host accepted (=, #, /, UTF-8 and
    # so on). They are read after quoted strings and comments are blanked, so an "@" inside a quoted
    # local part never counts; such a recipient still names its domain.
    ENVELOPE_ADDRESS = /[^\s<>;,()@"]+@[A-Z0-9.-]+\.[A-Z]{2,}/i
    NAMED_DOMAIN = /@([A-Z0-9.-]+\.[A-Z]{2,})/i
    # The for clause a host writes is the last clause before the date. Text the sender chose (the HELO
    # name, the MAIL FROM) lands in earlier positions, so only the final clause counts. "< @domain>"
    # and a bare "@domain" (Exim writes no brackets) are recipients whose quoted local part was blanked.
    FOR_ITEM = /(?:<\s*[^\s<>;,()@]*\s*@[^\s<>;,()@]+\s*>|[^\s<>;,()@]*@[^\s<>;,()@]+)/
    FINAL_FOR = /(?:\A|\s)for\s+(#{FOR_ITEM}(?:[\s,]+#{FOR_ITEM})*)[\s,]*\z/i
    Hop = Struct.new(:by_host, :recipients, :domains, :ambiguous)
    # A message to thousands of our addresses should not store thousands of matches.
    MAX_MATCHES = 50
    MAX_TRACE = 100

    Result = Struct.new(:primary, :routed_via, :matches, :trace, keyword_init: true) do
      def unrouted? = primary.nil?
    end

    # catch_all_mailboxes: { mailbox => MX host or nil }, or a plain list of mailboxes.
    def self.call(mail, owned_names: Domain.owned_names, catch_all_mailboxes: Domain.catch_all_mailboxes)
      new(mail, owned_names, catch_all_mailboxes).call
    end

    def initialize(mail, owned_names, catch_all_mailboxes = {})
      @mail = mail
      @owned = owned_names.map { |n| n.to_s.downcase }
      pairs = catch_all_mailboxes.is_a?(Hash) ? catch_all_mailboxes.to_a : catch_all_mailboxes.map { |mailbox| [ mailbox, nil ] }
      @catch_all = pairs.to_h { |mailbox, host| [ mailbox.to_s.strip.downcase, host.to_s.strip.downcase.presence ] }
    end

    def call
      result = resolve
      @catch_all.key?(result.primary) ? look_past_catch_all_mailbox(result) : result
    end

    private

    # The domain is locked by the first envelope field, from the top, that names an owned domain, even
    # when its local part can't be read; every later choice stays on that domain. Reading stops at a
    # Received line that can't be read with confidence, since anything below it may be the sender's.
    # If that happens before anything locked, the host's recipient may be in the unreadable line, so
    # To/Cc don't decide either: the message is unrouted.
    def resolve
      envelope, locked, stopped = envelope_in_document_order
      addressed = ADDRESS_HEADERS.flat_map { |name| addresses_in(name) }
      trace = as_hashes((envelope + addressed).first(MAX_TRACE))
      trace << { "header" => "received_ambiguous", "address" => stopped } if stopped

      owned_envelope = envelope.select { |_, a| owned?(a) }
      owned_addressed = addressed.select { |_, a| owned?(a) }
      matches = (owned_envelope + owned_addressed).map(&:last).uniq.first(MAX_MATCHES)
      owned_addressed = [] if stopped && locked.nil?
      if locked
        owned_envelope = owned_envelope.select { |_, a| domain_of(a) == locked }
        owned_addressed = owned_addressed.select { |_, a| domain_of(a) == locked }
      end

      if (hit = owned_envelope.first)
        Result.new(primary: hit[1], routed_via: "hdr:#{envelope_label(hit[1], owned_envelope)}", matches: matches, trace: trace)
      elsif (hit = owned_addressed.first)
        Result.new(primary: hit[1], routed_via: "to:#{hit[0]}", matches: matches, trace: trace)
      else
        trace << { "header" => "domain_unreadable", "address" => locked } if locked
        Result.new(primary: nil, routed_via: "unrouted", matches: [], trace: trace)
      end
    end

    # [[header, address]...] top down, the locked domain, and the by host of the line reading stopped at.
    def envelope_in_document_order
      envelope = []
      locked = nil
      fields_in_document_order.each do |name, value|
        if name.casecmp?("Received")
          hop = received_hop(value)
          return [ envelope, locked, hop.by_host.to_s ] if hop.ambiguous
          found = hop.recipients.map { |address| [ "Received", address ] }
          domains = hop.domains
        elsif (header = ENVELOPE_HEADERS.find { |known| known.casecmp?(name) })
          addresses, domains = envelope_addresses(value)
          found = addresses.map { |address| [ header, address ] }
        else
          next
        end
        locked ||= domains.find { |domain| owned_domain?(domain) }
        envelope.concat(found)
      end
      [ envelope, locked, nil ]
    end

    # The address comes from position; the label names the most specific envelope header that
    # carries it, so registrar mail still reads hdr:X-Original-To even when its forwarder's
    # Received line sits above that header.
    def envelope_label(address, owned_envelope)
      ranked = ENVELOPE_HEADERS + [ "Received" ]
      owned_envelope.select { |_, a| a == address }.map(&:first).min_by { |header| ranked.index(header) }
    end

    # Same domain only, so the domain decision never changes.
    #
    # First the trace fields (original-recipient headers and single-recipient Received hops), read
    # from the top down, so the host's own hops count before anything the sender wrote below them.
    # The mailbox is skipped there because the host writes it on everything itself. Then To, Cc,
    # Resent-To, where the mailbox counts.
    #
    # Without an MX host the scan cannot tell where the host's hops end, so it keeps reading below
    # the MX hop. Two accepted residuals follow, both confined to the mailbox's own domain and no
    # worse than a forged To: mail really sent to the mailbox can be relabelled by a trace header
    # the sender planted below the MX hop, and so can mail whose MX hop names several recipients.
    #
    # With the domain's MX host set, the MX hop is the topmost Received by that host at or below
    # the topmost trace field naming the mailbox. The host's forwarding hops sit above where it
    # delivered to the mailbox, so they never count, even when they share the MX's parent domain.
    # Headers the sender wrote sit below the real MX hop, so they can't move that starting point up
    # past it. Inside the host's own lines, text copied from the SMTP session (HELO, MAIL FROM) is
    # never read as a clause (received_hop), and if any Received from the starting point down to the
    # MX hop is still ambiguous, the mailbox stays.
    #
    # The MX hop is final: its single "for" wins even when it names the mailbox, and nothing below it
    # is read. If it names no single recipient, only the host-written fields above it count, then
    # To/Cc. If it names an address off this domain, the mailbox stays. If no hop by that host is
    # found the mailbox stays too, but only while the sender planted none: the setting has to name a
    # host the real MX hop carries, or a Received planted below can match instead. A delivery hop
    # below the mailbox stamp that carries the MX host's name matches first and keeps the mailbox,
    # so name the MX server itself in that case. When the host writes nothing naming the mailbox, a
    # stamp the sender planted can move the starting point down; that gets no more than a forged To.
    def look_past_catch_all_mailbox(result)
      mailbox = result.primary
      domain = domain_of(mailbox)
      mx_host = @catch_all[mailbox]
      fields = trace_fields
      trace = result.trace + [ { "header" => "catch_all_mailbox", "address" => mailbox } ]

      if mx_host
        delivered = fields.index { |_, addresses, _, _| addresses.include?(mailbox) } || 0
        below = fields.drop(delivered).index { |header, _, by_hosts, _| header == "Received" && by_hosts.any? { |host| host_matches?(host, mx_host) } }
        if below.nil?
          return keep(result, trace + [ { "header" => "catch_all_mx_host_missing", "address" => mx_host } ])
        end
        mx_index = delivered + below
        if fields[delivered..mx_index].any? { |_, _, _, ambiguous| ambiguous }
          return keep(result, trace + [ { "header" => "catch_all_ambiguous_received", "address" => mailbox } ])
        end
        mx_for = fields[mx_index][1]
        if mx_for.size == 1
          return keep(result, trace) unless domain_of(mx_for.first) == domain
          return recovered(result, trace, "Received", mx_for.first) unless mx_for.first == mailbox
          return keep(result, trace + [ { "header" => "Received", "address" => mailbox } ])
        end
        fields = fields.first(mx_index)
      end

      hit = fields.flat_map { |header, addresses, _, _| addresses.map { |address| [ header, address ] } }
                  .find { |_, address| domain_of(address) == domain && address != mailbox } ||
            ADDRESS_HEADERS.flat_map { |name| addresses_in(name) }.find { |_, address| domain_of(address) == domain }
      return keep(result, trace) if hit.nil? || hit[1] == mailbox

      recovered(result, trace, *hit)
    end

    def keep(result, trace) = Result.new(**result.to_h.merge(trace: trace))

    def recovered(result, trace, header, address)
      found = { "header" => header, "address" => address }
      trace += [ found ] unless trace.include?(found)
      Result.new(primary: address, routed_via: "catch-all:#{header}",
                 matches: (result.matches + [ address ]).uniq.first(MAX_MATCHES), trace: trace)
    end

    def host_matches?(host, mx_host) = host == mx_host || host.end_with?(".#{mx_host}")

    def addresses_in(name)
      header_values(name).flat_map { |value| extract(value).map { |address| [ name, address ] } }
    end

    # [header, addresses, by-hosts, ambiguous] for each trace field, top down. A Received hop counts
    # only with a single recipient: one listing several does not say which this copy was for.
    def trace_fields
      fields_in_document_order.filter_map do |name, value|
        if name.casecmp?("Received")
          hop = received_hop(value)
          [ "Received", hop.recipients.size == 1 ? hop.recipients : [], [ hop.by_host ].compact, hop.ambiguous ]
        elsif (header = ORIGINAL_RECIPIENT_HEADERS.find { |known| known.casecmp?(name) })
          [ header, envelope_addresses(value).first, [], false ]
        end
      end
    end

    # The Mail gem regroups fields by name, which loses which hop wrote what. Read the raw header
    # block instead, unfolding continuation lines. Stray 8-bit bytes are scrubbed, not fatal.
    def fields_in_document_order
      @fields_in_document_order ||= begin
        raw = @mail.header.raw_source.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        if raw.empty?
          @mail.header.fields.map { |f| [ f.name.to_s, f.value.to_s ] }
        else
          raw.split(/\r?\n(?![ \t])/).filter_map do |field|
            name, value = field.split(":", 2)
            [ name.strip, value.gsub(/\r?\n[ \t]+/, " ").strip ] if value
          end
        end
      rescue StandardError
        []
      end
    end

    # Reads one Received field the way its host wrote it: the host after the first "by" clause and
    # the recipients of the final "for" clause before the date. The client's HELO name follows
    # "from" and is the sender's choice, so a "by" there is not a clause. The field is ambiguous,
    # carrying text the sender steered into it, when a comment or quoted string never closes, when
    # it has a second "by" or "for" clause, or when a "by" follows its last ";".
    def received_hop(value)
      clean, closed = received_tokens(value)
      last = clean.rindex(";")
      tokens = (last ? clean[0...last] : clean).split
      start = tokens.first&.casecmp?("from") ? 2 : 0
      ambiguous = !closed || tokens.drop(start).count { |token| token.casecmp?("by") } > 1 ||
                  (last && clean[(last + 1)..].split.any? { |token| token.casecmp?("by") })
      by = by_position(tokens, start)
      return Hop.new(nil, [], [], ambiguous ? true : false) if by.nil? || tokens[by + 1].nil?

      rest = tokens[(by + 2)..]
      ambiguous ||= tokens[by + 1].casecmp?("by") || rest.count { |token| token.casecmp?("for") } > 1
      clause = rest.join(" ")[FINAL_FOR, 1].to_s
      Hop.new(tokens[by + 1].downcase.chomp("."), clause.scan(ENVELOPE_ADDRESS).map(&:downcase).uniq,
              clause.scan(NAMED_DOMAIN).flatten.map(&:downcase).uniq, ambiguous ? true : false)
    rescue StandardError
      Hop.new(nil, [], [], true)
    end

    def by_position(tokens, start)
      (start...tokens.size).find { |i| tokens[i].casecmp?("by") } ||
        (1 if start == 2 && tokens[1]&.casecmp?("by")) # "from (comment) by host": no HELO name
    end

    # Addresses and the domains named in an envelope header, read like a for clause.
    def envelope_addresses(value)
      clean, = received_tokens(value.to_s)
      [ clean.scan(ENVELOPE_ADDRESS).map(&:downcase).uniq, clean.scan(NAMED_DOMAIN).flatten.map(&:downcase).uniq ]
    end

    # Comments can nest, and both comments and quoted strings allow escaped characters. Each is
    # replaced with whitespace so removing one cannot join two tokens into a clause. A quoted string
    # inside a comment is opaque too: hosts copy the MAIL FROM into comments such as
    # (envelope-from <"a) b"@example.net>) without escaping its parentheses. The second value says
    # whether every comment and quoted string was closed.
    def received_tokens(value)
      clean = +""
      depth = 0
      quoted = false
      escaped = false
      value.each_char do |char|
        if escaped
          escaped = false
        elsif (depth.positive? || quoted) && char == "\\"
          escaped = true
        elsif quoted
          quoted = false if char == '"'
        elsif char == '"'
          quoted = true
          clean << " " if depth.zero?
        elsif depth.positive?
          depth += 1 if char == "("
          depth -= 1 if char == ")"
        elsif char == "("
          depth = 1
          clean << " "
        else
          clean << char
        end
      end
      [ clean, depth.zero? && !quoted ]
    end

    def domain_of(address) = address.to_s.split("@").last.to_s

    def header_values(name)
      @mail.header.fields.select { |f| f.name.to_s.casecmp?(name) }.map { |f| f.value.to_s }
    rescue StandardError
      []
    end

    def extract(value)
      value.to_s.scan(ADDRESS).map(&:downcase).uniq
    end

    def owned?(address) = owned_domain?(address.split("@").last.to_s)

    def owned_domain?(domain) = domain != Mailroom::POSTMARK_INBOUND_DOMAIN && @owned.include?(domain)

    def as_hashes(trace)
      trace.map { |header, address| { "header" => header, "address" => address } }
    end
  end
end
