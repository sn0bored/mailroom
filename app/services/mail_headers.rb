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

  # The first From header's address, lowercased, or nil. Read leniently: a From the Mail gem can't
  # parse still names its sender, so a malformed one can't dodge a sender block.
  def self.sender_address(raw)
    value = fields(raw).find { |name, _| name == "from" }&.last.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    parsed = begin
      Array(Mail::Field.new("From", value).field.addresses).first
    rescue StandardError
      nil
    end
    address = parsed || value[/<\s*([^<>\s]+@[^<>\s]+?)\s*>/, 1] || value[/[^\s<>()",;:]+@[^\s<>()",;:]+/]
    address.to_s.downcase.presence
  end
end
