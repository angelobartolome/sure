class AddInvestmentValueNetToPluggyItems < ActiveRecord::Migration[8.1]
  def change
    add_column :pluggy_items, :investment_value_net, :boolean, default: true, null: false
  end
end
