# frozen_string_literal: true

module PluggyItem::Unlinking
  # Concern that encapsulates unlinking logic for a Pluggy item.
  extend ActiveSupport::Concern

  # Idempotently remove all connections between this Pluggy item and local accounts.
  # - Detaches any AccountProvider links for each PluggyAccount
  # - Detaches Holdings that point at the AccountProvider links
  # Returns a per-account result payload for observability
  #
  # `disposition` says what happens to the data this provider imported. The
  # vocabulary lives in ProviderDisconnectable:
  #
  #   retain  -- keep every account, balance and transaction. The default: the
  #              data describes the family's money, not the connection that
  #              fetched it.
  #   discard -- also remove what this provider imported. Destructive and
  #              irreversible, so it is only accepted from a provider that has
  #              declared `self.supports_discard = true` on its item model and
  #              implemented the removal.
  #
  # Only retain is implemented; Financekit::Purge shows how discard would work.
  def unlink_all!(dry_run: false, disposition: ProviderDisconnectable::DEFAULT_DISPOSITION)
    # Rejected rather than ignored: silently retaining data after being asked to
    # delete it is the one failure here that would matter to a family.
    unless disposition.to_s == ProviderDisconnectable::RETAIN
      raise ArgumentError, "PluggyItem does not implement the #{disposition} disposition"
    end

    results = []

    pluggy_accounts.find_each do |provider_account|
      links = AccountProvider.where(provider_type: "PluggyAccount", provider_id: provider_account.id).to_a
      link_ids = links.map(&:id)
      result = {
        provider_account_id: provider_account.id,
        name: provider_account.name,
        provider_link_ids: link_ids
      }
      results << result

      next if dry_run

      begin
        ActiveRecord::Base.transaction do
          # Detach holdings for any provider links found
          if link_ids.any?
            Holding.where(account_provider_id: link_ids).update_all(account_provider_id: nil)
          end

          # Destroy all provider links
          links.each do |ap|
            ap.destroy!
          end
        end
      rescue StandardError => e
        Rails.logger.warn(
          "PluggyItem Unlinker: failed to fully unlink provider account ##{provider_account.id} (links=#{link_ids.inspect}): #{e.class} - #{e.message}"
        )
        # Record error for observability; continue with other accounts
        result[:error] = e.message
      end
    end

    results
  end
end
