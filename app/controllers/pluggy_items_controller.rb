# frozen_string_literal: true

class PluggyItemsController < ApplicationController
  # Credentials and account links are family-wide settings: admins only, as for Lunch Flow.
  before_action :require_admin!
  before_action :set_pluggy_item, only: [ :update, :destroy, :sync, :setup_accounts, :complete_account_setup ]
  before_action :set_configured_pluggy_item, only: [ :preload_accounts, :select_accounts, :link_accounts, :select_existing_account, :link_existing_account ]

  def create
    @pluggy_item = Current.family.pluggy_items.build(pluggy_item_params)

    if @pluggy_item.save
      redirect_to settings_providers_path, notice: t(".success"), status: :see_other
    else
      render_provider_panel("pluggy", alert: @pluggy_item.errors.full_messages.join(", "))
    end
  end

  def update
    # The credential fields render empty; leaving them empty keeps the saved values.
    attributes = pluggy_item_params
    attributes = attributes.except(:client_id) if attributes[:client_id].blank?
    attributes = attributes.except(:client_secret) if attributes[:client_secret].blank?

    if @pluggy_item.update(attributes)
      # Balances and holdings are valued during sync, so a new basis needs a resync.
      @pluggy_item.sync_later if @pluggy_item.saved_change_to_investment_value_net? && !@pluggy_item.syncing?
      render_provider_panel("pluggy", notice: t(".success"))
    else
      render_provider_panel("pluggy", alert: @pluggy_item.errors.full_messages.join(", "))
    end
  end

  def destroy
    @pluggy_item.destroy_later
    redirect_to settings_providers_path, notice: t(".success")
  end

  def sync
    @pluggy_item.sync_later unless @pluggy_item.syncing?

    respond_to do |format|
      format.html { redirect_back_or_to accounts_path }
      format.json { head :ok }
    end
  end

  def preload_accounts
    @pluggy_item.sync_later unless @pluggy_item.syncing?
    redirect_to select_accounts_pluggy_items_path(accountable_type: params[:accountable_type], return_to: params[:return_to])
  end

  def select_accounts
    @accountable_type = params[:accountable_type]
    @return_to = safe_return_to(params[:return_to])
    @pluggy_accounts = @pluggy_item.unlinked_pluggy_accounts.order(:name)

    if @pluggy_accounts.empty?
      frame_redirect_to new_account_path, alert: t(".no_accounts_found")
      return
    end

    render layout: false
  end

  def link_accounts
    selected_ids = params[:selected_account_ids] || []
    if selected_ids.empty?
      redirect_to select_accounts_pluggy_items_path, alert: t(".no_accounts_selected")
      return
    end

    accountable_type = params[:accountable_type] || "Depository"
    created_count = link_new_accounts(@pluggy_item.unlinked_pluggy_accounts.where(id: selected_ids).where.not(name: [ nil, "" ])) do |pluggy_account|
      suggested_type, suggested_subtype = pluggy_account.suggested_accountable_type
      [ accountable_type, (suggested_subtype if suggested_type == accountable_type) ]
    end

    if created_count > 0
      redirect_to accounts_path, notice: t(".success", count: created_count)
    else
      redirect_to select_accounts_pluggy_items_path, alert: t(".link_failed")
    end
  end

  def select_existing_account
    @account = Current.family.accounts.find(params[:account_id])
    @pluggy_accounts = @pluggy_item.unlinked_pluggy_accounts.order(:name)
  end

  def link_existing_account
    account = Current.family.accounts.find(params[:account_id])
    pluggy_account = @pluggy_item.pluggy_accounts.find(params[:pluggy_account_id])

    if pluggy_account.account_provider.present?
      redirect_to account_path(account), alert: t(".provider_account_already_linked")
      return
    end

    pluggy_account.ensure_account_provider!(account)
    @pluggy_item.sync_later unless @pluggy_item.syncing?

    redirect_to account_path(account), notice: t(".success", account_name: account.name)
  end

  def setup_accounts
    @unlinked_accounts = @pluggy_item.unlinked_pluggy_accounts.order(:name)

    if @unlinked_accounts.empty?
      redirect_to accounts_path, notice: t(".all_accounts_linked")
    end
  end

  # Links the selected Pluggy accounts, each as the Sure type its Pluggy kind suggests:
  # checking and savings as Depository, cards as CreditCard, the per-connection
  # investments account as Investment.
  def complete_account_setup
    selected_ids = Array(params[:selected_accounts]).compact_blank

    if selected_ids.empty?
      redirect_to setup_accounts_pluggy_item_path(@pluggy_item), alert: t(".no_accounts")
      return
    end

    created_count = link_new_accounts(@pluggy_item.unlinked_pluggy_accounts.where(id: selected_ids), &:suggested_accountable_type)

    if created_count > 0
      redirect_to accounts_path, notice: t(".success", count: created_count)
    else
      redirect_to setup_accounts_pluggy_item_path(@pluggy_item), alert: t(".creation_failed", error: t(".no_accounts"))
    end
  end

  private

    def set_pluggy_item
      @pluggy_item = Current.family.pluggy_items.find(params[:id])
    end

    def set_configured_pluggy_item
      @pluggy_item = Current.family.pluggy_items.first
      return if @pluggy_item&.credentials_configured?

      alert = t("pluggy_items.errors.no_credentials_configured")
      if request.get? || request.head?
        frame_redirect_to settings_providers_path, alert: alert
      else
        redirect_to settings_providers_path, alert: alert
      end
    end

    def pluggy_item_params
      params.require(:pluggy_item).permit(
        :name,
        :sync_start_date,
        :client_id,
        :client_secret,
        :item_ids,
        :investment_value_net
      )
    end

    # Creates and links a Sure account for each Pluggy account, typed by the block's
    # [accountable_type, subtype], then syncs the item. Returns how many were linked.
    def link_new_accounts(pluggy_accounts)
      created_count = pluggy_accounts.count do |pluggy_account|
        accountable_type, subtype = yield(pluggy_account)
        pluggy_account.create_linked_account!(accountable_type, subtype: subtype)
        true
      rescue => e
        DebugLogEntry.capture(
          category: "provider_sync", level: "error", message: e.message, source: self.class.name,
          provider_key: "pluggy", family: Current.family, metadata: { pluggy_account_id: pluggy_account.id }
        )
        false
      end

      @pluggy_item.sync_later if created_count > 0 && !@pluggy_item.syncing?
      created_count
    end
end
