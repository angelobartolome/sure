require "test_helper"

# Mapping rules for Pluggy dates, money, institutions, account names and category codes.
class Pluggy::MappingTest < ActiveSupport::TestCase
  def account(overrides = {})
    { id: "acc-1", itemId: "item-1", type: "BANK", subtype: "CHECKING_ACCOUNT", name: "Conta Corrente",
      number: "0001/12345-6", balance: 1000.1, currencyCode: "BRL" }.merge(overrides).with_indifferent_access
  end

  def cdb(overrides = {})
    { id: "inv-1", itemId: "item-1", type: "FIXED_INCOME", subtype: "CDB", name: "CDB - NU FINANCEIRA", balance: 100,
      rate: 100, rateType: "CDI", dueDate: "2027-08-25T03:00:00.000Z" }.merge(overrides).with_indifferent_access
  end

  test "keeps date-only values (midnight UTC, also .001Z) on the same day" do
    assert_equal Date.new(2026, 11, 20), Pluggy::Mapping.local_date("2026-11-20T00:00:00.000Z")
    assert_equal Date.new(2026, 11, 20), Pluggy::Mapping.local_date("2026-11-20T00:00:00.001Z")
    assert_equal Date.new(2026, 11, 20), Pluggy::Mapping.local_date("2026-11-20")
  end

  test "maps the Brazilian-midnight and end-of-day shapes to the Brazilian date" do
    assert_equal Date.new(2026, 11, 20), Pluggy::Mapping.local_date("2026-11-20T03:00:00.000Z")
    assert_equal Date.new(2026, 11, 20), Pluggy::Mapping.local_date("2026-11-21T02:59:00.000Z")
    assert_equal Date.new(2026, 11, 20), Pluggy::Mapping.local_date("2026-11-21T02:59:59.999Z")
  end

  test "converts real timestamps to the Brazilian date" do
    assert_equal Date.new(2026, 11, 20), Pluggy::Mapping.local_date("2026-11-21T01:30:00.000Z")
    assert_equal Date.new(2026, 11, 21), Pluggy::Mapping.local_date("2026-11-21T15:00:00.000Z")
  end

  test "rounds float amounts to cents" do
    assert_equal BigDecimal("55.90"), Pluggy::Mapping.money(55.900000000001)
  end

  test "values a position gross, before the taxes withheld on redemption" do
    assert_equal BigDecimal("3503.36"), Pluggy::Mapping.investment_value(cdb(balance: 3407.06, amount: 3503.36, amountWithdrawal: 3407.06))
    assert_equal BigDecimal("400"), Pluggy::Mapping.investment_value(cdb(balance: 400, amount: nil))
    assert_equal BigDecimal("0"), Pluggy::Mapping.investment_value(cdb(balance: nil))
  end

  test "values a position net, after the taxes withheld on redemption" do
    assert_equal BigDecimal("3407.06"), Pluggy::Mapping.investment_value(cdb(balance: 3407.06, amount: 3503.36), net: true)
    assert_equal BigDecimal("500"), Pluggy::Mapping.investment_value(cdb(balance: nil, amount: 500), net: true)
    assert_equal BigDecimal("0"), Pluggy::Mapping.investment_value(cdb(balance: nil), net: true)
  end

  test "names bank accounts by kind and cards by product" do
    nubank = account(name: "Nu Pagamentos S.A. - Instituicao de Pagamento", marketingName: "Nu Pagamentos S.A. (Conta Pre-paga)", number: "12345678-9")
    assert_equal "Nubank - Checking 6789", Pluggy::Mapping.bank_account_name(nubank, institution: "Nubank")
    assert_equal "Itau - Savings 3456", Pluggy::Mapping.bank_account_name(account(subtype: "SAVINGS_ACCOUNT"), institution: "Itau")
    assert_equal "Banco Exterior - Checking USD 5678", Pluggy::Mapping.bank_account_name(account(currencyCode: "USD", number: "7XB45678"), institution: "Banco Exterior")
    card = account(type: "CREDIT", subtype: "CREDIT_CARD", name: "gold-classic", number: "4417")
    assert_equal "Nubank - Card gold-classic 4417", Pluggy::Mapping.bank_account_name(card, institution: "Nubank")
    assert_equal "Nubank - Investments", Pluggy::Mapping.investments_account_name("Nubank")
  end

  test "names accounts in the current locale" do
    I18n.with_locale(:"pt-BR") do
      assert_equal "Nubank - Conta corrente 6789", Pluggy::Mapping.bank_account_name(account(number: "12345678-9"), institution: "Nubank")
      assert_equal "Itau - Poupança 3456", Pluggy::Mapping.bank_account_name(account(subtype: "SAVINGS_ACCOUNT"), institution: "Itau")
      card = account(type: "CREDIT", subtype: "CREDIT_CARD", name: "gold-classic", number: "4417")
      assert_equal "Nubank - Cartão gold-classic 4417", Pluggy::Mapping.bank_account_name(card, institution: "Nubank")
      named_card = account(type: "CREDIT", subtype: "CREDIT_CARD", marketingName: "Cartão Gold", number: "4417")
      assert_equal "Nubank - Cartão Gold 4417", Pluggy::Mapping.bank_account_name(named_card, institution: "Nubank")
      assert_equal "Nubank - Investimentos", Pluggy::Mapping.investments_account_name("Nubank")
    end
  end

  test "picks the institution from label, connector, then bank code" do
    meu_pluggy = { id: 200, name: "MeuPluggy" }
    with_compe = [ account(bankData: { transferNumber: "260/0001/12345678-9" }) ]

    assert_equal "Meu Nubank", Pluggy::Mapping.institution_name(label: "Meu Nubank", connector: meu_pluggy, accounts: with_compe)
    assert_equal "Banco Inter", Pluggy::Mapping.institution_name(label: nil, connector: { id: 1, name: "Banco Inter" }, accounts: with_compe)
    assert_equal "Nubank", Pluggy::Mapping.institution_name(label: nil, connector: meu_pluggy, accounts: with_compe)
    assert_nil Pluggy::Mapping.institution_name(label: nil, connector: meu_pluggy, accounts: [ account(bankData: { transferNumber: "7XB45678" }) ])
    assert_equal "Itau", Pluggy::Mapping.institution_from_compe("341/1234/5678-9")
    assert_nil Pluggy::Mapping.institution_from_compe("8114/1234")
  end

  test "suggests Sure account types" do
    assert_equal [ "Depository", "checking" ], Pluggy::Mapping.suggested_account_type(account)
    assert_equal [ "Depository", "savings" ], Pluggy::Mapping.suggested_account_type(account(subtype: "SAVINGS_ACCOUNT"))
    assert_equal [ "CreditCard", "credit_card" ], Pluggy::Mapping.suggested_account_type(account(type: "CREDIT", subtype: "CREDIT_CARD"))
  end

  test "groups fixed income by item, product and rate, ignoring maturity" do
    assert_equal "item-1.cdb-cdi-100-", Pluggy::Mapping.fixed_income_group_key(cdb)
    assert_equal Pluggy::Mapping.fixed_income_group_key(cdb), Pluggy::Mapping.fixed_income_group_key(cdb(id: "inv-2", dueDate: "2028-01-01T03:00:00.000Z"))
    assert_not_equal Pluggy::Mapping.fixed_income_group_key(cdb), Pluggy::Mapping.fixed_income_group_key(cdb(rate: 120))
    assert_not_equal Pluggy::Mapping.fixed_income_group_key(cdb), Pluggy::Mapping.fixed_income_group_key(cdb(subtype: "LCI"))
    assert_not_equal Pluggy::Mapping.fixed_income_group_key(cdb), Pluggy::Mapping.fixed_income_group_key(cdb(itemId: "item-2"))
    assert_nil Pluggy::Mapping.fixed_income_group_key(cdb(type: "EQUITY", subtype: "STOCK"))
    assert_nil Pluggy::Mapping.fixed_income_group_key(cdb(type: "MUTUAL_FUND"))
  end

  test "names a fixed-income group by its shared terms" do
    assert_equal "CDB 100% CDI", Pluggy::Mapping.fixed_income_group_name(cdb)
    assert_equal "CDB 120% CDI", Pluggy::Mapping.fixed_income_group_name(cdb(rate: 120.0))
    assert_equal "CDB IPCA + 6%", Pluggy::Mapping.fixed_income_group_name(cdb(rate: nil, rateType: "IPCA", fixedAnnualRate: 6))
    assert_equal "CDB 13.2% a.a.", Pluggy::Mapping.fixed_income_group_name(cdb(rate: nil, rateType: nil, fixedAnnualRate: 13.2))
  end

  test "classifies own money from Pluggy category codes" do
    assert_equal "transfer", Pluggy::Mapping.own_money("04000000")
    assert_equal "card_payment", Pluggy::Mapping.own_money("05100000")
    assert_equal "investment", Pluggy::Mapping.own_money("03010000")
    assert_nil Pluggy::Mapping.own_money("03060000") # interest and dividends are income
    assert_nil Pluggy::Mapping.own_money("05000000") # generic transfers (could be a third party)
    assert_nil Pluggy::Mapping.own_money("08010000")
    assert_nil Pluggy::Mapping.own_money(nil)
  end
end
