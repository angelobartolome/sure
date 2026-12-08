# frozen_string_literal: true

class CreatePluggyItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    # Create provider items table (stores per-family connection credentials)
    create_table :pluggy_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name

      # Institution metadata
      t.string :institution_id
      t.string :institution_name
      t.string :institution_domain
      t.string :institution_url
      t.string :institution_color

      # Status and lifecycle
      t.string :status, default: "good"
      t.boolean :scheduled_for_deletion, default: false
      t.boolean :pending_account_setup, default: false

      # Sync settings
      t.datetime :sync_start_date

      # Raw data storage
      t.jsonb :raw_payload
      t.jsonb :raw_institution_payload

      # Provider-specific credential fields
      t.string :client_id
      t.text :client_secret
      t.text :item_ids

      t.timestamps
    end

    add_index :pluggy_items, :status

    # Create provider accounts table (stores individual account data from provider)
    create_table :pluggy_accounts, id: :uuid do |t|
      t.references :pluggy_item, null: false, foreign_key: true, type: :uuid

      # Account identification
      t.string :name
      t.string :pluggy_account_id
      t.string :account_number

      # Account details
      t.string :currency
      t.decimal :current_balance, precision: 19, scale: 4
      t.string :account_status
      t.string :account_type
      t.string :provider

      # Metadata and raw data
      t.jsonb :institution_metadata
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload

      # Sync settings
      t.date :sync_start_date

      # Pluggy specifics: the Pluggy item (connection) the account belongs to, what it is
      # ("bank", "credit" or "investments", the latter one synthetic account per item
      # holding every position), positions and their BUY/SELL, and sync markers.
      t.string :pluggy_item_external_id
      t.string :kind
      t.jsonb :raw_holdings_payload
      t.jsonb :raw_investment_transactions_payload
      t.datetime :transactions_synced_through
      t.date :history_synced_from

      t.timestamps
    end

    add_index :pluggy_accounts, [ :pluggy_item_id, :pluggy_account_id ], unique: true
  end
end
