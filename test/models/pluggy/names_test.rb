require "test_helper"

# Payee and description rules for Brazilian bank text; merchant names here are invented.
class Pluggy::NamesTest < ActiveSupport::TestCase
  def tx(overrides = {})
    { id: "t", accountId: "a", date: "2026-11-20T00:00:00.000Z", description: "x", amount: -10, type: "DEBIT", status: "POSTED" }.merge(overrides)
  end

  test "title-cases shouted names, keeping Portuguese particles and short acronyms" do
    assert_equal "Sol Seguros de Vida e Previdencia", Pluggy::Names.title_case("SOL SEGUROS DE VIDA E PREVIDENCIA")
    assert_equal "XP Investimentos", Pluggy::Names.title_case("XP INVESTIMENTOS")
    assert_equal "Joana Prado Lima", Pluggy::Names.title_case("JOANA PRADO LIMA")
  end

  test "leaves mixed-case names alone" do
    assert_equal "iFood", Pluggy::Names.title_case("iFood")
    assert_equal "Cafe Aurora", Pluggy::Names.title_case("Cafe Aurora")
  end

  {
    "Compra débito Cafe Aurora" => "Cafe Aurora",
    "Compra débito CASA DAS TINTAS" => "Casa das Tintas",
    "Pix enviado JOANA PRADO LIMA" => "Joana Prado Lima",
    "TED recebida TED 123.4567ORION BCO S" => "Orion Bco S",
    "Transferência enviada|Horizonte Valores Dtvm Ltda" => "Horizonte Valores",
    "HORIZONTE VALORES DTVM LTDA." => "Horizonte Valores",
    "SOL SEGUROS DE VIDA E PREVIDENCIA S.A." => "Sol Seguros de Vida e Previdencia",
    "XP INVESTIMENTOS S.A." => "XP Investimentos",
    "Mercadolivre*Mercadol" => "Mercado Livre",
    "Mercado*Mercadolivre" => "Mercado Livre",
    "Ec *Melimais" => "Mercado Livre",
    "Dm*Spotify" => "Spotify",
    "Clubelivro* Mensal" => "Clubelivro",
    "Apple.Com/Bill" => "Apple",
    "APPLECOMBILL" => "Apple",
    "Appleads/Apple228" => "Apple Ads",
    "Google Workspace_part3" => "Google Workspace",
    "Google Youtube" => "YouTube",
    "Reddit Inc Ads" => "Reddit Ads",
    "IFD*IFOOD" => "iFood",
    "Estorno de compra débito -IFD*IFOOD" => "iFood",
    "Doces Arte Em Bolo" => "Doces Arte em Bolo",
    "PIX MERCADO PAGO INSTITUICAO DE PAGAMENTO LTDA" => "Mercado Pago",
    "QUINTALPAG INSTITUICAO DE PAGAMENTO S.A." => "Quintalpag",
    "SANTANDER SOCIEDADE DE CREDITO, FINANCIAMENTO E INVESTIMENTO S.A." => "Santander",
    "Saída APLICACAO RESERVA FACIL" => "Aplicacao Reserva Facil"
  }.each do |raw, expected|
    test "clean_name #{raw} -> #{expected}" do
      assert_equal expected, Pluggy::Names.clean_name(raw)
    end
  end

  test "payee prefers the merchant, then the other party, then the description" do
    assert_equal "iFood", Pluggy::Names.payee_name(tx(merchant: { name: "IFOOD.COM AGENCIA DE RESTAURANTES ONLINE S.A." }), institution: "Nubank")
    assert_equal "Carla Mendes Rocha", Pluggy::Names.payee_name(tx(paymentData: { receiver: { name: "CARLA MENDES ROCHA" } }, description: "Pix enviado CARLA"), institution: "Nubank")
    assert_equal "Mercearia Boa Vista", Pluggy::Names.payee_name(tx(description: "Compra débito Mercearia Boa Vista"), institution: "Itau")
  end

  test "payee of interest is named after the institution" do
    assert_equal "Rendimentos Itau", Pluggy::Names.payee_name(tx(type: "CREDIT", amount: 3.2, categoryId: "03060000", description: "Rendimentos RENDIMENTO CONTA REMUNERADA"), institution: "Itau")
  end

  test "IOF charges and refunds share one payee" do
    assert_equal "IOF", Pluggy::Names.payee_name(tx(description: "IOF de compra internacional"), institution: "Nubank")
    assert_equal "IOF", Pluggy::Names.payee_name(tx(type: "CREDIT", description: "IOF de volta de Reddit Inc Ads"), institution: "Nubank")
  end

  test "describe turns bank phrasing into short readable descriptions" do
    assert_equal "Cafe Aurora", Pluggy::Names.describe(tx(description: "Compra débito Cafe Aurora"), "Cafe Aurora")
    assert_equal "Pix para Joana Prado", Pluggy::Names.describe(tx(description: "Pix enviado JOANA PRADO"), "Joana Prado")
    assert_equal "Pix de Joao", Pluggy::Names.describe(tx(type: "CREDIT", description: "Pix recebido JOAO"), "Joao")
    assert_equal "TED de Orion Bco S", Pluggy::Names.describe(tx(type: "CREDIT", description: "TED recebida TED 123.4567ORION BCO S"), "Orion Bco S")
    assert_equal "IOF compra internacional", Pluggy::Names.describe(tx(description: "IOF de compra internacional"), "IOF")
    assert_equal "IOF estorno - Reddit Ads", Pluggy::Names.describe(tx(type: "CREDIT", description: "IOF de volta de Reddit Inc Ads"), "IOF")
    assert_equal "Rendimentos", Pluggy::Names.describe(tx(type: "CREDIT", categoryId: "03060000", description: "Rendimentos RENDIMENTO CONTA REMUNERADA"), "Rendimentos Itau")
  end

  test "describe handles refunds, IOF, direct debits, payments and in/out prefixes" do
    assert_equal "Estorno iFood", Pluggy::Names.describe(tx(type: "CREDIT", description: "Estorno de compra débito -IFD*IFOOD"), "iFood")
    assert_equal "IOF - Reddit Ads", Pluggy::Names.describe(tx(description: 'IOF de "Reddit Inc Ads"'), "IOF")
    assert_equal "Débito automático Cia Luz", Pluggy::Names.describe(tx(description: "Débito automático DA CIA LUZ 12345678"), "Cia Luz")
    assert_equal "Pagamento para Instituto para Animais", Pluggy::Names.describe(tx(description: "Pagamento efetuado|INSTITUTO PARA ANIMAIS"), "Instituto para Animais")
    assert_equal "Aplicacao Reserva Facil", Pluggy::Names.describe(tx(description: "Saída APLICACAO RESERVA FACIL"), "x")
  end

  test "describe keeps sentences and adds installments" do
    assert_equal "Pagamento de fatura", Pluggy::Names.describe(tx(description: "Pagamento de fatura"), "Nubank")
    assert_equal "Mercado Livre (2/6)", Pluggy::Names.describe(
      tx(description: "Mercadolivre*Mercadol", creditCardMetadata: { installmentNumber: 2, totalInstallments: 6 }), "Mercado Livre"
    )
  end
end
