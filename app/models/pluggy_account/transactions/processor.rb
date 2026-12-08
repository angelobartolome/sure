# frozen_string_literal: true

# Imports the transactions of the last fetch window, then deletes Pluggy entries that
# Pluggy no longer returns (it deletes and re-creates some transactions under new ids,
# e.g. card charges around statement close). Deletion only happens when the data is
# trustworthy (docs/providers/pluggy.md, "Deletions"):
# - the Pluggy item was healthy and returned at least one transaction for the account
# - the entry lies inside the window, away from its edges (UTC vs local dates)
# - the entry is not protected (user-edited, excluded, locked) and not part of a transfer
# - no more than max(5, 10%) of the window's Pluggy entries would go
class PluggyAccount::Transactions::Processor
  EDGE_MARGIN_START = 3.days
  EDGE_MARGIN_END = 1.day
  MIN_DELETION_CAP = 5
  MAX_DELETION_SHARE = 0.10

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    window = pluggy_account.transactions_window
    return { imported: 0, failed: 0, deleted: 0 } unless window

    transactions = pluggy_account.stored_transactions
    imported = 0
    failed = 0

    transactions.each do |transaction|
      entry = PluggyEntry::Processor.new(transaction, pluggy_account: pluggy_account, category_lookup: category_lookup).process
      imported += 1 if entry
    rescue => e
      failed += 1
      Rails.logger.error("PluggyAccount::Transactions::Processor - #{e.class}: #{e.message} (pluggy_account #{pluggy_account.id})")
    end

    deleted = failed.zero? ? delete_missing(window, transactions) : 0
    { imported: imported, failed: failed, deleted: deleted }
  end

  private

    def account
      pluggy_account.account
    end

    def category_lookup
      @category_lookup ||= PluggyEntry::CategoryLookup.new(
        family: account.family,
        pluggy_names: pluggy_account.pluggy_item.raw_institution_payload&.dig("categories") || {},
        enabled: account.enable_category_matcher?
      )
    end

    def delete_missing(window, transactions)
      return 0 unless window["item_healthy"] && transactions.any?

      from = Date.iso8601(window["window_from"]) + EDGE_MARGIN_START
      to = Date.iso8601(window["window_to"]) - EDGE_MARGIN_END
      return 0 if from > to

      seen_ids = transactions.map { |transaction| PluggyEntry::Processor.external_id(transaction["id"]) }
      in_window = account.entries.where(source: "pluggy", entryable_type: "Transaction", date: from..to)
      candidates = in_window.where.not(external_id: seen_ids).includes(:entryable).reject do |entry|
        entry.protected_from_sync? || entry.entryable.transfer.present?
      end
      return 0 if candidates.empty?

      cap = [ MIN_DELETION_CAP, (in_window.count * MAX_DELETION_SHARE).floor ].max
      if candidates.size > cap
        DebugLogEntry.capture(
          category: "provider_sync",
          level: "warn",
          message: "Pluggy no longer returns #{candidates.size} transactions; deletion skipped (limit #{cap})",
          source: self.class.name,
          provider_key: "pluggy",
          account: account,
          account_provider: pluggy_account.account_provider,
          metadata: { pluggy_account_id: pluggy_account.pluggy_account_id, window_from: from.iso8601, window_to: to.iso8601 }
        )
        return 0
      end

      candidates.each(&:destroy!)
      candidates.size
    end
end
