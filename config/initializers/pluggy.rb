# Pluggy integration runtime configuration
Rails.application.configure do
  # Pending transactions (card charges before posting) are imported with a Pending badge
  # and settle in place, since Pluggy keeps the same id. Set PLUGGY_INCLUDE_PENDING=0 to
  # import posted transactions only. Future-dated installments are always skipped.
  config.x.pluggy.include_pending = !ENV["PLUGGY_INCLUDE_PENDING"].to_s.strip.downcase.in?(%w[0 false no])
end
