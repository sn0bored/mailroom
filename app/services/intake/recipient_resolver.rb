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
    DOMAIN = /\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}\z/
    # A Received field as its host wrote it (received_hop). domains: every domain its for clause names.
    Hop = Struct.new(:by_host, :recipients, :domains, :ambiguous)
    # A field read to look past a catch-all mailbox. A Received hop's addresses hold its recipient only
    # when it names exactly one.
    TraceField = Struct.new(:header, :addresses, :domains, :by_host, :ambiguous)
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
      fields_in_document_order
      if @headers_unreadable
        return Result.new(primary: nil, routed_via: "unrouted", matches: [], trace: as_hashes([ [ "headers_unreadable", "" ] ]))
      end

      envelope, locked, stopped = envelope_in_document_order
      addressed = ADDRESS_HEADERS.flat_map { |name| addresses_in(name) }
      owned_envelope = envelope.select { |_, a| owned?(a) }
      owned_addressed = addressed.select { |_, a| owned?(a) }
      matches = (owned_envelope + owned_addressed).map(&:last).uniq.first(MAX_MATCHES)
      owned_addressed = [] if stopped && locked.nil?
      if locked
        owned_envelope = owned_envelope.select { |_, a| domain_of(a) == locked }
        owned_addressed = owned_addressed.select { |_, a| domain_of(a) == locked }
      end

      notes = stopped ? [ [ "received_ambiguous", stopped ] ] : []
      if (hit = owned_envelope.first)
        primary = hit[1]
        routed_via = "hdr:#{envelope_label(hit[1], owned_envelope)}"
      elsif (hit = owned_addressed.first)
        primary = hit[1]
        routed_via = "to:#{hit[0]}"
      else
        notes << [ "domain_unreadable", locked ] if locked
        primary = nil
        routed_via = "unrouted"
        matches = []
      end
      trace = as_hashes((envelope + addressed).first(MAX_TRACE - notes.size) + notes)
      Result.new(primary: primary, routed_via: routed_via, matches: matches, trace: trace)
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
          # One envelope field naming two of our domains can't say which one this copy was for.
          return [ envelope, locked, header ] if domains.count { |domain| owned_domain?(domain) } > 1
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
    # the MX hop: mail sent to the mailbox, or to several addresses, can be relabelled on the same
    # domain by a trace header the sender planted. No worse than a forged To.
    #
    # With the MX host set, the MX hop is the topmost Received by that host at or below the topmost
    # trace field naming the mailbox, so the host's forwarding hops above that stamp never count.
    # The MX hop is final and nothing below it is read: its one recipient wins even when it is the
    # mailbox, and a for clause that isn't one readable recipient keeps the mailbox. Only a hop with
    # no for clause at all leaves it to the fields above it, then To/Cc. Any ambiguous Received from
    # the stamp to the MX hop keeps the mailbox, as does a recipient off this domain. The README's
    # "Domains that keep a hosted mailbox" covers what the setting must name and what's left open.
    def look_past_catch_all_mailbox(result)
      mailbox = result.primary
      domain = domain_of(mailbox)
      mx_host = @catch_all[mailbox]
      fields = trace_fields
      trace = result.trace + [ { "header" => "catch_all_mailbox", "address" => mailbox } ]

      if mx_host
        delivered = fields.index { |field| field.addresses.include?(mailbox) } || 0
        below = fields.drop(delivered).index { |field| field.header == "Received" && field.by_host && host_matches?(field.by_host, mx_host) }
        if below.nil?
          return keep(result, trace + [ { "header" => "catch_all_mx_host_missing", "address" => mx_host } ])
        end
        mx_index = delivered + below
        if fields[delivered..mx_index].any?(&:ambiguous)
          return keep(result, trace + [ { "header" => "catch_all_ambiguous_received", "address" => mailbox } ])
        end
        mx = fields[mx_index]
        if mx.addresses.size == 1
          return keep(result, trace) unless domain_of(mx.addresses.first) == domain
          return recovered(result, trace, "Received", mx.addresses.first) unless mx.addresses.first == mailbox
          return keep(result, trace + [ { "header" => "Received", "address" => mailbox } ])
        end
        return keep(result, trace + [ { "header" => "catch_all_mx_unreadable", "address" => mailbox } ]) if mx.domains.any?
        fields = fields.first(mx_index)
      end

      hit = fields.flat_map { |field| field.addresses.map { |address| [ field.header, address ] } }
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

    def trace_fields
      fields_in_document_order.filter_map do |name, value|
        if name.casecmp?("Received")
          hop = received_hop(value)
          TraceField.new("Received", hop.recipients.size == 1 ? hop.recipients : [], hop.domains, hop.by_host, hop.ambiguous)
        elsif (header = ORIGINAL_RECIPIENT_HEADERS.find { |known| known.casecmp?(name) })
          addresses, domains = envelope_addresses(value)
          TraceField.new(header, addresses, domains, nil, false)
        end
      end
    end

    # The Mail gem regroups fields by name, which loses which hop wrote what. Read the raw header
    # block instead, unfolding continuation lines. Stray 8-bit bytes are scrubbed, not fatal. If the
    # block can't be read at all, the message is unrouted rather than left to To/Cc.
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
        @headers_unreadable = true
        []
      end
    end

    def received_hop(value) = (@hops ||= {})[value] ||= read_received(value)

    # Reads one Received field the way its host wrote it: the host after the first "by" clause and the
    # recipients right after its one "for". The client's HELO name follows "from" and is the sender's
    # choice, so a "by" there is not a clause. The field is ambiguous, carrying text the sender
    # steered into it, when a comment or quoted string never closes; when it has a second "by" or
    # "for" clause, a "for" with no address after it, a for clause naming more than one domain, or a
    # "by" after its last ";"; or, on a line with a from clause (where HELO, MAIL FROM and RCPT text
    # land), when a comment or quoted string hides a "by" or "for" word.
    def read_received(value)
      clean, closed, hidden = blank_comments_and_quotes(value)
      last = clean.rindex(";")
      tokens = (last ? clean[0...last] : clean).split
      start = tokens.first&.casecmp?("from") ? 2 : 0
      # With no HELO name ("from (comment) by host"), the by clause sits at index 1, so count from there.
      count_from = start == 2 && tokens[1]&.casecmp?("by") ? 1 : start
      by = by_position(tokens, start)
      by_host = by && tokens[by + 1]
      rest = by_host ? tokens[(by + 2)..] : []
      fors = rest.each_index.select { |i| rest[i].casecmp?("for") }
      ambiguous = [
        !closed,
        tokens.drop(count_from).count { |token| token.casecmp?("by") } > 1,
        by_host&.casecmp?("by"),
        fors.size > 1,
        last && clean[(last + 1)..].split.any? { |token| token.casecmp?("by") },
        start == 2 && hidden.split(/[\s()"<>]+/).any? { |word| word.casecmp?("by") || word.casecmp?("for") }
      ].any?
      return Hop.new(nil, [], [], ambiguous) unless by_host

      items = fors.empty? ? [] : rest[(fors.first + 1)..].take_while { |token| token.include?("@") || token.match?(/\A[<>,]+\z/) }
      ambiguous ||= fors.any? && items.none? { |token| token.include?("@") }
      addresses, domains = addresses_and_domains(items.join(" "))
      ambiguous ||= domains.size > 1
      Hop.new(by_host.downcase.chomp("."), addresses, domains, ambiguous)
    rescue StandardError
      Hop.new(nil, [], [], true)
    end

    def by_position(tokens, start)
      (start...tokens.size).find { |i| tokens[i].casecmp?("by") } ||
        (1 if start == 2 && tokens[1]&.casecmp?("by")) # "from (comment) by host": no HELO name
    end

    def envelope_addresses(value)
      clean, = blank_comments_and_quotes(value.to_s)
      addresses_and_domains(clean)
    end

    # Address tokens in envelope text whose comments and quoted strings are blanked. Hosts accept any
    # local part (=, #, /, UTF-8 and so on), so the local part is taken as is. The domain is what
    # follows a token's last "@", so an "@" inside a local part never picks it. A token whose local
    # part is empty (a quoted one was blanked) or holds another "@" or a bracket still names its
    # domain, but gives no address.
    def addresses_and_domains(text)
      addresses = []
      domains = []
      text.split(/[\s<>,;]+/).each do |token|
        local, at, domain = token.rpartition("@")
        domain = domain.downcase.chomp(".")
        next if at.empty? || !domain.match?(DOMAIN)

        domains << domain
        addresses << "#{local.downcase}@#{domain}" unless local.empty? || local.match?(/[@()"\\\[\]]/)
      end
      [ addresses.uniq, domains.uniq ]
    end

    # Comments can nest, and both comments and quoted strings allow escaped characters. Each is
    # replaced with whitespace so removing one cannot join two tokens into a clause. A quoted string
    # inside a comment is opaque too: hosts copy the MAIL FROM into comments such as
    # (envelope-from <"a) b"@example.net>) without escaping its parentheses. Returns the blanked text,
    # whether every comment and quoted string closed, and the text they held.
    def blank_comments_and_quotes(value)
      clean = +""
      hidden = +""
      depth = 0
      quoted = false
      escaped = false
      value.each_char do |char|
        inside = depth.positive? || quoted
        if escaped
          escaped = false
        elsif inside && char == "\\"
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
        hidden << char if inside
      end
      [ clean, depth.zero? && !quoted, hidden ]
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
