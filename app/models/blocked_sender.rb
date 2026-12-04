class BlockedSender < ApplicationRecord
  before_validation { self.pattern = pattern.to_s.strip.downcase }

  validates :pattern, presence: true, uniqueness: { case_sensitive: false }
  validate :address_or_domain

  # True when any of the addresses matches a block on its address, the address without a +tag, or
  # its exact domain. Addresses are read loosely so their form can't hide them: invisible format
  # characters, an obs-route prefix (<@a,@b:...>), a quoted local part ("boss"@ is boss@), a quoted
  # or escaped "@" in the local part, or trailing dots on the domain.
  def self.blocks?(*addresses)
    keys = addresses.flatten.flat_map { |address| match_keys(address) }.uniq
    keys.any? && where("LOWER(pattern) IN (?)", keys).exists?
  end

  def self.match_keys(address)
    address = address.to_s.downcase.gsub(/\p{Cf}/, "").strip.delete_prefix("<").delete_suffix(">").sub(/\A(?:@[^:,]*[:,])+/, "")
    local, at, domain = address.rpartition("@")
    domain = domain.sub(/\.+\z/, "")
    local = local[1..-2] if local.match?(%r{\A"[a-z0-9!#$%&'*+/=?^_`{|}~.-]+"\z})
    return [] if at.empty? || local.empty? || domain.empty?

    [ "#{local}@#{domain}", "#{local.sub(/\+.*\z/m, "")}@#{domain}", domain ].uniq
  end

  private

  def address_or_domain
    parts = pattern.to_s.split("@", -1)
    valid = parts.size == 1 && Domain::HOSTNAME.match?(parts.first.to_s)
    valid ||= parts.size == 2 && parts.first.match?(/\A[^\s@]+\z/) && Domain::HOSTNAME.match?(parts.last)
    errors.add(:pattern, "must be an email address or a bare domain") unless valid
  end
end
