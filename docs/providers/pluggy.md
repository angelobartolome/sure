# Setting Up Pluggy (Brazil)

[Pluggy](https://pluggy.ai) is a Brazilian open-finance aggregator. Sure reads your bank
accounts, credit cards and investments from Pluggy with your own application credentials.
Access is read-only: the integration only uses `GET` endpoints and cannot move money.

> [!NOTE]
> This integration is built for personal use through **Meu Pluggy**, where you connect
> your banks yourself and authorize your own Pluggy application to read them. It does not
> include the Pluggy Connect widget, so connections are made in Meu Pluggy, not in Sure.

## 1. Create a Pluggy Application

1. Sign in to the [Pluggy dashboard](https://dashboard.pluggy.ai) and create an application.
2. Copy its **client ID** and **client secret**.

Client secrets expire **180 days** after they are generated. Note the date: an expired
secret is the first thing that breaks (see [Troubleshooting](#troubleshooting)).

## 2. Connect Your Banks in Meu Pluggy

1. Go to [meu.pluggy.ai](https://meu.pluggy.ai) and connect each bank (Nubank, Itaú, …).
2. Authorize your application to read them.
3. Copy the **item ID** of each connection. An item is one connection to one bank.

## 3. Add Pluggy to Sure

1. In Sure, go to **Settings > Providers** and find the **Pluggy** panel.
2. Enter the client ID and secret.
3. Enter the item IDs, one per line or comma-separated. Each may carry a label naming the
   bank:

   ```
   0c1d2e3f-0000-4000-8000-000000000000:Corretora
   7a8b9c0d-0000-4000-8000-000000000000
   ```

   Meu Pluggy hides the real bank behind every connection. Without a label, Sure names it
   from the bank code (COMPE) of its accounts, which covers the common banks. Use a label
   for any other institution.
4. Optionally set a **sync start date**. Empty means the last 12 months, the most Pluggy
   keeps; an earlier date is clamped to 12 months.
5. Save, then set up the new accounts from the **Accounts** page.

### Accounts

Each item gives you:

| Pluggy | Sure account | Name |
| --- | --- | --- |
| `BANK` checking | Depository (checking) | `Nubank - Conta Corrente 6789` |
| `BANK` savings | Depository (savings) | `Nubank - Poupanca 6789` |
| `CREDIT` card | Credit card | `Nubank - Cartao Ultravioleta 2292` |
| All investment positions | One Investment (brokerage) account | `Nubank - Investimentos` |

The type shown is the one suggested at setup. You can also link a Pluggy account to an
existing Sure account. Non-BRL accounts get the currency in the name, and the last four
digits of the account number are appended when known.

The investments account exists only when the item has at least one position.

## 4. Syncing

Every sync, for each item: read the item's health, its accounts and balances, its
investments, and then the transactions of the linked accounts.

- **First sync** of an account: from the sync start date, or 365 days back.
- **Later syncs**: the 30 days before the last successful fetch, to catch late, changed
  and deleted transactions. Moving the start date earlier fetches the missing history
  once.
- Balances come from Pluggy on every sync and are applied after the transactions, as the
  account's current balance ([balance anchors](../hosting/balance-anchors.md)).
- Transactions are deduplicated by their Pluggy id, so re-syncing never creates
  duplicates.

### Pluggy API

The client ([`Provider::Pluggy`](../../app/models/provider/pluggy.rb)) handles a few
Pluggy quirks:

- `POST /auth` returns an API key valid for 2 hours. Sure caches it for 110 minutes and
  fetches a new one once on a `401`.
- Transactions come from `/v2/transactions`, which pages with a `next` cursor. That cursor
  comes back **without the date filters**, so following it literally returns nothing.
  Sure keeps the original query and lets `next` override it.
- Page-numbered endpoints (accounts, investments, investment transactions) are requested
  once without paging parameters, then `page=2..totalPages`.
- On `429`, Sure waits `Retry-After` seconds (at most 60) and retries, up to 3 times.

### Dates

Pluggy sends every date in UTC, in several shapes that mean the same thing. Sure reads
them as follows ([`Pluggy::Mapping.local_date`](../../app/models/pluggy/mapping.rb)):

- Midnight UTC (`…T00:00:00.000Z`, and `….001Z` on card transactions) is a plain date
  and is kept as is. Shifting it to Brasília time would move it to the previous day.
- Any other time (`T03:00:00Z`, `T02:59:59.999Z`, real Pix times) is converted to
  `America/Sao_Paulo`.

### Amounts and direction

- Direction comes from `type` (`DEBIT` / `CREDIT`) only. The sign of `amount` differs by
  account kind: bank debits are negative, card purchases positive.
- Amounts are rounded to cents (Pluggy sends floats like `55.900000000001`).
- Purchases in another currency: `amount` and `currencyCode` are in the original
  currency, `amountInAccountCurrency` in the account's. Sure books the account-currency
  amount and keeps the original in `extra["pluggy"]` as `fx_from` / `fx_amount`.
- A card's balance is what is owed **including future installments**, so it can be well
  above the current bill. Sure stores it as the card's liability balance; the anchor
  absorbs the installments that are not imported yet.

### Pending transactions

Card charges before posting are imported and marked **Pending**. Pluggy keeps the same
id when a charge posts, so it settles in place. Future-dated transactions (card
installments) are always skipped until their date.

To import posted transactions only:

```
PLUGGY_INCLUDE_PENDING=0
```

### Names

Bank text is turned into a readable payee and a short Portuguese description
([`Pluggy::Names`](../../app/models/pluggy/names.rb)): `Compra débito`, `Pix enviado`,
card processor prefixes (`DM*`), legal suffixes (`LTDA`, `S.A.`) and common merchant
spellings are cleaned up, and installments get `(3/10)`. The bank's original text goes
into the notes when it differs. A merchant is attached only when Pluggy reports one.

### What Sure stores in `extra["pluggy"]`

| Key | Meaning |
| --- | --- |
| `pending` | Pluggy's `PENDING` status, except a card's open-bill charges (below) |
| `unbilled` | A card charge in the open bill, which Open Finance marks `PENDING` |
| `category_id`, `category`, `subcategory` | Pluggy's category id and its Portuguese group and subcategory names |
| `own_money` | `transfer`, `card_payment` or `investment` (see below) |
| `fx_from`, `fx_amount` | Original currency and amount of a foreign purchase |
| `installment` | `3/10` for card installments |
| `operation_type` | Pluggy's `operationType` (Pix, TED, boleto, …) |

### Own money and transfers

Pluggy's category marks money moving between your own accounts:

- `04xxxxxx`: transfer to the same person → `transfer`
- `05100000`: credit card payment → `card_payment`
- `03xxxxxx` except `0306xxxx` (interest and dividends, which is income): investment
  applications and redemptions → `investment`

Sure records this in `own_money` and gives such transactions no category, but does not
change their kind. Matching is left to Sure's own transfer matcher, which runs after
every sync. Its matches are **suggestions** that stay pending, and leave both
transactions untouched, until you confirm them.

### Categories

Pluggy categorizes almost every transaction. Its top-level group (in Portuguese, e.g.
`Supermercado`, `Transporte`) is matched to your categories **by exact name**, ignoring
case and accents. Anything else stays uncategorized for your rules and Sure's AI
categorization. The hint follows the account's category matcher setting, and own-money
transactions never get one.

### Investments

All positions of an item go into its one investment account, grouped into holdings
([`PluggyAccount::Investments::Positions`](../../app/models/pluggy_account/investments/positions.rb)):

- **Fixed income** with the same product and rate terms is one holding, named by its
  terms: every `CDB 100% CDI` of one item becomes a single holding. Pluggy repeats the
  issuer's name for every application, so names are not used; maturity is deliberately
  not part of the group.
- **Listed assets** (`EQUITY`, `ETF` with a ticker) are one holding per ticker, resolved
  through Sure's security lookup.
- **Everything else** (funds, COE, pension) is one holding per position.

Positions without a market ticker get a synthetic, offline ticker
(`PLUGGY:<hash>`) derived from their Pluggy identity, never from their name. They are
counted in units of R$ 1: quantity is the position's value, price is 1. Closed positions
(`TOTAL_WITHDRAWAL` or a zero value) are dropped. The account's balance is the sum of the open
positions' values.

Each connection chooses how positions are valued, with "Show investments net of taxes" in its
provider settings (`pluggy_items.investment_value_net`). On, the default, a position is worth
Pluggy's `balance`: what a redemption pays out after the income tax and IOF withheld, as the bank
apps show it. That value steps up on the dates a position moves to a lower tax bracket. Off, it is
worth the gross `amount`, before those taxes. Changing the setting resyncs the connection.

Investment `BUY` and `SELL` are booked as **cash movements** on the investments account
(`Aplicação - CDB 100% CDI`, `Resgate - …`), and also as **trades** (see below). A `SELL` uses the net amount,
which is what reaches the checking account. As plain transactions they can be matched by
the transfer matcher against the checking-account side, so an application becomes a
transfer instead of an expense once you confirm it.

Two corrections are made to Pluggy's movements
([`Pluggy::InvestmentMovements`](../../app/models/pluggy/investment_movements.rb)):

- **Missing applications.** Some fixed-income positions come with no `BUY` (seen with
  Nubank, for positions opened after a certain date), although they keep their purchase or
  issue date and the amount invested (`amountOriginal`). For those, the application is
  made up from the position (external id `pluggy_invtx_synthetic-<investment id>`,
  `extra["pluggy"]["from_position"]`). If Pluggy sends the real `BUY` later, it takes over
  that entry, keeping its transfer and edits.
- **Rollovers.** A matured position reinvested by the bank the same day is reported as a
  `SELL` of the old position and a `BUY` of the new one for the same (net) amount. No money
  leaves the investments account, so neither is booked, and earlier bookings are removed
  unless edited or in a transfer. A real redemption and a new application of exactly the
  same amount on the same day would also be read as a rollover.

Each `BUY` and `SELL` also gets a trade on the position's holding
([`PluggyAccount::Investments::TradesProcessor`](../../app/models/pluggy_account/investments/trades_processor.rb),
external id `pluggy_invtrade_<id>`): a `BUY` adds its amount in units at price 1, a `SELL`
removes its gross amount, with the difference to the net amount (taxes) as the fee.
Rollovers get trades too. The cash movement brings the money in and the trade turns it
into units, so cash stays at zero. The trades are what let Sure rebuild each
holding's history backwards from today's snapshot. Without them the account was worth
zero before its first sync. Each unit-priced security also gets a price of 1 at the
start of the account's history, so units held before the first trade have a value.
Yield is not a movement, so past values are today's value less what was applied since:
earlier days include yield earned later. Trades are never removed when their row leaves
Pluggy's 30-day window, because older redemptions are not fetched again.

Exchange-traded positions get trades too, with Pluggy's quantity and price (`quantity`,
`value`), so their past values follow market prices. Each one is paired with a cash entry
of the same amount (`pluggy_invfund_<id>`, `Aporte - META` / `Retirada - …`, a funds
movement kept out of budgets), so the account's cash stays at zero. Pluggy repeats a
trading note's fees on every row of the note, so fees are left out. US share classes are
looked up with a dash (`BRK.B` as `BRK-B`). A market match with a different ticker or
exchange (BRK.B once came back as the ETF `BRKC`, PRIO3 as `PRIO3.BA` in Buenos Aires) is
ignored for an offline security; BRL tickers may carry B3's `.SA`. A position keeps the
market security it was matched to before, so a rate-limited lookup does not move it to an
offline one between syncs, and snapshots of a position on another security (and the
history calculated on it) are removed, so the position is not counted twice. History
reaches back to the sync's start date.

Sure normally keeps the value a sync reported as a checkpoint once a newer one arrives.
For the investments account the past comes from holdings and trades valued at market
prices, and Pluggy's figure (often a day behind on prices) disagrees with them, so a
checkpoint would show the gap as cash on that day and every day before it. The sync moves
the current value forward to today instead. Some brokers give Pluggy little trade history
(Clear returned only recent sales), and then the holdings still start at the first sync.

Applications and rollovers are checked over the whole history fetched so far (each
position's history comes in one request), not only the 30-day window, so a late
application still lands on its own date.

This applies to fixed income and funds only. Exchange-traded positions (`EQUITY`, which
includes stocks, real-estate funds and BDRs, and `ETF`) get no cash movements: a broker
settles their trades as one net amount per trading note, two business days later and
after fees (e.g. `Operações em Bolsa … Nota Nº …` on the broker's cash account), so
per-trade movements could never match it. They get trades instead (next section).
To keep a settlement out of income and expenses, turn it into a transfer to the
investments account, for example with a rule on the settlement's name and the action
"set as transfer or payment".

## Item health

Each sync reads every item (`GET /items/{id}`) and raises a warning when:

| Signal | Warning |
| --- | --- |
| `status` is not `UPDATED`, or `executionStatus` is not `SUCCESS` / `PARTIAL_SUCCESS` | The item is unhealthy; deletions are skipped for it. |
| `lastUpdatedAt` older than 3 days | The data is stale. A Meu Pluggy connection can stop refreshing while still reporting `UPDATED`. Reconnect it in Meu Pluggy. |
| `consentExpiresAt` within 14 days, or past | The consent is expiring or expired. An expired consent returns **empty lists, not errors**. |
| No investments returned for an item that had positions | Pluggy keeps redeemed positions (`TOTAL_WITHDRAWAL`), so an empty list means missing data. The last known positions and balance are kept instead of zeroing the account. |

Warnings appear on the sync every time they apply, and are written to Sure's debug log
once, when they first appear. A failure on one item is logged and does not stop the
others.

## Deletions

Pluggy deletes and re-creates some transactions under new ids, for example card charges
around statement close. Sure mirrors this by deleting Pluggy entries that are no longer
returned, but only when the data can be trusted
([`PluggyAccount::Transactions::Processor`](../../app/models/pluggy_account/transactions/processor.rb)):

- the item was healthy and returned at least one transaction for the account, and every
  transaction of this sync imported without error;
- the entry lies inside the fetch window, away from its edges (3 days at the start,
  1 day at the end), where UTC and local dates disagree;
- the entry is not protected (edited by you, excluded or locked) and not part of a
  transfer;
- no more than 5 entries, or 10% of the window's Pluggy entries if that is more, would
  go. Above the cap nothing is deleted and a warning is logged.

Without these guards, an expired consent would wipe the history.

## Limitations

- Meu Pluggy refreshes each connection about once a day, and Sure cannot trigger a
  refresh. Syncing more often does not give newer data.
- Investment history before the first sync is not available: Pluggy reports current
  positions, so the account starts from today's value.
- Reconnecting a bank in Meu Pluggy creates a new item with new ids. Replace the item ID
  in Sure and expect duplicates in the overlap.
- Transfers to banks that aren't connected, and cross-currency transfers, have no partner
  to match.
- No Pluggy Connect widget: connections are managed in Meu Pluggy.

## Troubleshooting

**Connection requires update**
The client ID or secret is wrong, or the secret expired (180 days). Generate a new secret
in the Pluggy dashboard and update it in the provider panel.

**Data stopped changing / a stale warning**
The connection stopped refreshing in Meu Pluggy. Reconnect the bank there; if it gets a
new item ID, update it in Sure.

**An account is missing**
Check its item ID is listed in the panel, then finish setup from the Accounts page. An
investments account appears only once the item has positions.

**Sync errors**
Provider sync failures, health warnings and skipped deletions are captured in Sure's
debug log (super admin: **Settings > Debug**), filtered by the `pluggy` provider key.

## Credit cards

- **Open-bill charges are booked, not pending.** Open Finance marks everything in a card's
  open bill `PENDING` until the bill closes, the bill payment included, although the
  charges are final. A `PENDING` card transaction that names its bill (`billPostDate`,
  `billForecastDate` in `creditCardMetadata`) is booked, with `extra["pluggy"]["unbilled"]`.
  Left pending, Sure would keep the whole open bill out of the balance and miss the
  payment, so the closed bill would look unpaid.
- **Future installments are left out of the balance.** Pluggy's card balance is the used
  limit, which includes installments billed in later months, while their transactions are
  dated in those months and only imported on their date. Card transactions are fetched up
  to three years ahead, and whatever is dated after today is subtracted from the balance.
  Each installment then enters the balance on its date, as a charge.
- **Close day.** Sure's statement close day is the last day of the closed bill, by
  purchase date. Nubank's "fecha dia 12" means the new bill starts on the 12th: a purchase
  on the 11th is posted on the 12th and goes into the next bill. For such a card, set the
  close day to 10.

