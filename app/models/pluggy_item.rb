# frozen_string_literal: true

class PluggyItem < ApplicationRecord
  include Syncable, Provided, Unlinking, Encryptable, DestroyableLater, ProviderDisconnectable

  # Set to true once this provider implements removal of the data it imported, so
  # a client may disconnect with disposition "discard". Left false until then:
  # the capability is advertised to API clients, and claiming it without the
  # implementation would tell a family their data was deleted when it was not.
  # See Unlinking#unlink_all! and Financekit::Purge for the worked example.
  self.supports_discard = false

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  # Encrypt sensitive credentials and raw provider payloads if ActiveRecord
  # encryption is configured
  if encryption_ready?
    encrypts :client_id, deterministic: true
    encrypts :client_secret, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  # Pluggy connection ids, one per line or comma-separated, each with an optional label
  # ("<uuid>:Corretora"). Meu Pluggy hides the bank behind every connection, so the label
  # names the institution when the bank code (COMPE) cannot.
  ITEM_CONFIG_PATTERN = /\A(?<id>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(?:\s*:\s*(?<label>.+))?\z/i

  # Item health thresholds (docs/providers/pluggy.md, "Item health").
  HEALTHY_STATUSES = %w[UPDATED].freeze
  HEALTHY_EXECUTION_STATUSES = %w[SUCCESS PARTIAL_SUCCESS].freeze
  STALE_AFTER = 3.days
  CONSENT_WARNING_WINDOW = 14.days

  attribute :name, :string, default: -> { I18n.t("pluggy_items.default_name") }

  validates :name, presence: true
  validates :client_id, presence: true, on: :create
  validates :client_secret, presence: true, on: :create
  validate :item_ids_must_be_valid

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :pluggy_accounts, dependent: :destroy
  has_many :accounts, through: :pluggy_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  # Family::Syncer discovers provider items reflectively and calls `syncable` on every
  # `*_items` association whose model includes Syncable. Omitting this scope breaks the
  # whole nightly family sync, not just this provider.
  scope :syncable, -> { active }

  def syncer
    PluggyItem::Syncer.new(self)
  end

  # Import data from provider API
  def import_latest_pluggy_data(sync: nil)
    provider = pluggy_provider
    unless provider
      Rails.logger.error "PluggyItem #{id} - Cannot import: provider is not configured"
      raise StandardError, I18n.t("pluggy_items.errors.provider_not_configured")
    end

    PluggyItem::Importer.new(self, pluggy_provider: provider, sync: sync).import
  rescue => e
    Rails.logger.error "PluggyItem #{id} - Failed to import data: #{e.message}"
    raise
  end

  # Process linked accounts after data import
  def process_accounts
    linked_pluggy_accounts.includes(account_provider: :account).map do |pluggy_account|
      result = PluggyAccount::Processor.new(pluggy_account).process
      { pluggy_account_id: pluggy_account.id, success: true, result: result }
    rescue => e
      Rails.logger.error "PluggyItem #{id} - Failed to process account #{pluggy_account.id}: #{e.message}"
      { pluggy_account_id: pluggy_account.id, success: false, error: e.message }
    end
  end

  # Schedule sync jobs for all linked accounts
  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    accounts.visible.map do |account|
      account.sync_later(
        parent_sync: parent_sync,
        window_start_date: window_start_date,
        window_end_date: window_end_date
      )
      { account_id: account.id, success: true }
    rescue => e
      Rails.logger.error "PluggyItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
      { account_id: account.id, success: false, error: e.message }
    end
  end

  def linked_pluggy_accounts
    pluggy_accounts.joins(:account_provider)
  end

  def unlinked_pluggy_accounts
    pluggy_accounts.unlinked
  end

  def sync_status_summary
    total_accounts = total_accounts_count
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts == 0
      I18n.t("pluggy_items.sync_status.no_accounts")
    elsif unlinked_count == 0
      I18n.t("pluggy_items.sync_status.synced", count: linked_count)
    else
      I18n.t("pluggy_items.sync_status.synced_with_setup", linked: linked_count, unlinked: unlinked_count)
    end
  end

  def linked_accounts_count
    linked_pluggy_accounts.count
  end

  def unlinked_accounts_count
    unlinked_pluggy_accounts.count
  end

  def total_accounts_count
    pluggy_accounts.count
  end

  def credentials_configured?
    client_id.present? && client_secret.present?
  end

  # [{ id: "<uuid>", label: "Corretora" or nil }, ...] from the item_ids field.
  def item_configs
    item_id_entries.filter_map do |entry|
      match = ITEM_CONFIG_PATTERN.match(entry)
      next unless match

      { id: match[:id].downcase, label: match[:label]&.strip.presence }
    end.uniq { |config| config[:id] }
  end

  # The last health snapshot of each Pluggy item, keyed by item id (see Importer).
  def item_snapshots
    (raw_payload.is_a?(Hash) ? raw_payload["items"] : nil) || {}
  end

  # True when Pluggy's data for this item can be trusted enough to delete entries it
  # no longer returns. An expired consent returns empty lists, not errors.
  def self.item_healthy?(item_data)
    data = (item_data || {}).with_indifferent_access
    HEALTHY_STATUSES.include?(data[:status].to_s) &&
      (data[:executionStatus].blank? || HEALTHY_EXECUTION_STATUSES.include?(data[:executionStatus].to_s))
  end

  # Health warnings for one Pluggy item: [{ code:, message: }].
  def self.item_warnings(item_data, label: nil, now: Time.current)
    data = (item_data || {}).with_indifferent_access
    name = label.presence || data[:id]
    warnings = []

    unless item_healthy?(data)
      warnings << { code: "item_unhealthy", message: I18n.t("pluggy_items.warnings.item_unhealthy", name: name, status: [ data[:status], data[:executionStatus] ].compact.join("/")) }
    end

    last_updated = parse_time(data[:lastUpdatedAt])
    if last_updated && last_updated < now - STALE_AFTER
      warnings << { code: "item_stale", message: I18n.t("pluggy_items.warnings.item_stale", name: name, days: ((now - last_updated) / 1.day).floor) }
    end

    consent_expires = parse_time(data[:consentExpiresAt])
    if consent_expires && consent_expires < now + CONSENT_WARNING_WINDOW
      key = consent_expires < now ? "consent_expired" : "consent_expiring"
      warnings << { code: key, message: I18n.t("pluggy_items.warnings.#{key}", name: name, date: I18n.l(consent_expires.to_date)) }
    end

    warnings
  end

  def self.parse_time(value)
    value.present? ? Time.iso8601(value.to_s) : nil
  rescue ArgumentError
    nil
  end

  private

    def item_id_entries
      item_ids.to_s.split(/[\n,]/).map(&:strip).reject(&:blank?)
    end

    def item_ids_must_be_valid
      invalid = item_id_entries.reject { |entry| ITEM_CONFIG_PATTERN.match?(entry) }
      errors.add(:item_ids, :invalid_entries, entries: invalid.join(", ")) if invalid.any?
    end
end
