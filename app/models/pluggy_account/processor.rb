# frozen_string_literal: true

# Turns what PluggyItem::Importer stored on a PluggyAccount into Sure data:
# - bank and card accounts: transactions, then the balance Pluggy reports
# - the investments account: BUY/SELL cash movements, holdings, BUY/SELL trades, then the
#   total value
class PluggyAccount::Processor
  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  # Runs in the family's locale: entry names are stored from a background job.
  def process
    I18n.with_locale(pluggy_account.pluggy_item.family.locale) { process_account }
  end

  private

    def process_account
      account = pluggy_account.account
      return unless account

      result =
        if pluggy_account.investments?
          PluggyAccount::Investments::TransactionsProcessor.new(pluggy_account).process
          PluggyAccount::Investments::HoldingsProcessor.new(pluggy_account).process
            .merge(PluggyAccount::Investments::TradesProcessor.new(pluggy_account).process)
        else
          PluggyAccount::Transactions::Processor.new(pluggy_account).process
        end

      # Anchor the reported balance AFTER importing, never before. The anchor is judged
      # against the imported ledger, so the transactions for this sync must already be
      # persisted when it is written. See Account::CurrentBalanceManager.
      balance = reported_balance(account)
      account.update!(
        balance: balance,
        cash_balance: pluggy_account.investments? ? 0 : balance,
        currency: pluggy_account.currency.presence || account.currency
      )
      roll_investment_anchor_forward(account) if pluggy_account.investments?
      account.set_current_balance(balance)

      account.broadcast_sync_complete
      result
    end

    # Sure keeps yesterday's reported value as a checkpoint when today's arrives. An
    # investments account's past values come from its holdings and trades, valued at market
    # prices, and Pluggy's figure (often a day behind on prices) disagrees with them, so the
    # gap would show up as cash on that day and every day before it. The current value moves
    # forward instead of leaving a checkpoint behind.
    def roll_investment_anchor_forward(account)
      anchor = account.valuations.current_anchor.includes(:entry).max_by { |v| [ v.entry.date, v.entry.created_at ] }
      return unless anchor && anchor.entry.date < Date.current
      return if account.entries.valuations.where(date: Date.current).exists?

      anchor.entry.update!(date: Date.current)
    end

    # Pluggy reports a card's balance as the amount owed, which is how Sure stores a
    # liability. It is the used limit, future installments included; those are left out
    # until their date (PluggyAccount#future_charges). Flip the sign only when the user
    # linked the account as the other side (a card as an asset, a bank account as a
    # liability).
    def reported_balance(account)
      balance = pluggy_account.current_balance || 0
      balance -= pluggy_account.future_charges if pluggy_account.credit?
      liability = account.accountable.classification == "liability"
      pluggy_account.credit? == liability ? balance : -balance
    end
end
