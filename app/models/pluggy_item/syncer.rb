# frozen_string_literal: true

class PluggyItem::Syncer
  include SyncStats::Collector

  attr_reader :pluggy_item

  def initialize(pluggy_item)
    @pluggy_item = pluggy_item
  end

  def perform_sync(sync)
    Rails.logger.info "PluggyItem::Syncer - Starting sync for item #{pluggy_item.id}"

    # Phase 1: Import data from provider API
    update_status(sync, "importing")
    import_result = pluggy_item.import_latest_pluggy_data(sync: sync)
    pluggy_item.update!(status: :good) if pluggy_item.requires_update?

    # Phase 2: Collect setup statistics
    finalize_setup_counts(sync)

    # Phase 3: Process data for linked accounts
    linked_pluggy_accounts = pluggy_item.linked_pluggy_accounts.includes(account_provider: :account)
    if linked_pluggy_accounts.any?
      update_status(sync, "processing")
      pluggy_item.process_accounts

      # Phase 4: Schedule balance calculations
      update_status(sync, "calculating")
      pluggy_item.schedule_account_syncs(
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )

      # Phase 5: Collect statistics
      account_ids = linked_pluggy_accounts.filter_map { |pa| pa.account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: "pluggy")
    end

    # Stale items, expiring consents and unhealthy items (docs/providers/pluggy.md)
    collect_warnings(sync, import_result)

    # Mark sync health
    collect_health_stats(sync, errors: Array(import_result&.dig(:errors)).presence)
  rescue Provider::Pluggy::Error => e
    raise unless PluggyItem::Importer.auth_error?(e)

    pluggy_item.update!(status: :requires_update)
    message = e.error_type == :client_secret_expired ? I18n.t("pluggy_items.warnings.client_secret_expired") : e.message
    DebugLogEntry.capture(
      category: "provider_sync", level: "error", message: message, source: self.class.name,
      provider_key: "pluggy", family: pluggy_item.family, metadata: { error_type: e.error_type, status: e.status }
    )
    collect_health_stats(sync, errors: [ { message: message, category: "auth_error" } ])
    raise
  rescue => e
    collect_health_stats(sync, errors: [ { message: e.message, category: "sync_error" } ])
    raise
  end

  # Called by Syncable after every sync; Pluggy has nothing to finish.
  def perform_post_sync
  end

  private

    def collect_warnings(sync, import_result)
      warnings = Array(import_result&.dig(:warnings))
      return if warnings.empty?

      collect_data_quality_stats(sync,
        warnings: warnings.size,
        details: warnings.map { |warning| { message: warning[:message], severity: "warning" } }
      )
    end

    def update_status(sync, key, **options)
      sync.update!(status_text: I18n.t("pluggy_items.sync.status.#{key}", **options)) if sync.respond_to?(:status_text)
    end

    def finalize_setup_counts(sync)
      update_status(sync, "checking_setup")

      unlinked_count = pluggy_item.unlinked_accounts_count

      if unlinked_count > 0
        pluggy_item.update!(pending_account_setup: true)
        update_status(sync, "needs_setup", count: unlinked_count)
      else
        pluggy_item.update!(pending_account_setup: false)
      end

      # Collect setup stats
      collect_setup_stats(sync, provider_accounts: pluggy_item.pluggy_accounts)
    end
end
