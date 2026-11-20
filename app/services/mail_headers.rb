# Read raw headers before the Mail gem collapses singleton fields such as From.
module MailHeaders
  # [name, value] pairs in the order they appear, folded lines joined.
  def self.fields(raw)
    head = raw.to_s.b.split(/\r?\n\r?\n/, 2).first.to_s
    head.each_line.with_object([]) do |line, fields|
      if line.match?(/\A[ \t]/)
        fields.last[1] = "#{fields.last[1]} #{line.strip}" if fields.any?
      elsif (separator = line.index(":"))
        fields << [ line[0, separator].strip.downcase, line[(separator + 1)..].strip ]
      end
    end
  end

  ADDRESS_LIKE = /[^\s<>()",;:]+@[^\s<>()",;:]+/

  # The first non-blank From header's address, lowercased, or nil. Read leniently: a From the Mail
  # gem can't parse still names its sender.
  def self.sender_address(raw)
    from_values(raw).each do |value|
      address = parsed_addresses(value).first || value[/<\s*([^<>\s]+@[^<>\s]+?)\s*>/, 1] || value[ADDRESS_LIKE]
      return address.downcase if address.present?
    end
    nil
  end

  # Every address any From header names, for checking sender blocks: a blank, malformed or second
  # From can't hide a blocked sender. A From the Mail gem can't parse is scanned for anything
  # address-shaped; one it can parse gives only its addresses, so a display name or comment that
  # mentions a blocked address doesn't block the real sender.
  def self.from_addresses(raw)
    from_values(raw).flat_map { |value| parsed_addresses(value).presence || value.scan(ADDRESS_LIKE) }.map(&:downcase).uniq
  end

  def self.from_values(raw)
    fields(raw).filter_map do |name, value|
      value.dup.force_encoding(Encoding::UTF_8).scrub if name == "from" && value.strip.present?
    end
  end

  def self.parsed_addresses(value)
    Array(Mail::Field.new("From", value).field.addresses)
  rescue StandardError
    []
  end
end
