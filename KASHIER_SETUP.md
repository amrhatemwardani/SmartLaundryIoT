# Kashier Payment Setup Guide

The project is wired to **Kashier Payment Sessions API v3** through two Supabase Edge Functions:

- `create-kashier-session` — authenticated endpoint that reserves the slot/top-up in Postgres and creates a Kashier hosted checkout session (`card` or `wallet`).
- `kashier-webhook` — public server-to-server webhook endpoint that verifies the `x-kashier-signature` HMAC-SHA256 header using your **Payment API Key**, checks amount/currency/merchant/reference, and atomically confirms the ticket or credits the student wallet.

The redirect page (`payment-result.html`) **never** marks a payment as paid from URL parameters. Only the verified server webhook can confirm a booking or add wallet balance.

## 1. Get your Kashier credentials

Sign in to your **Kashier Merchant Dashboard** (`https://merchant.kashier.io`), toggle **Test Mode** first, and go to **Developers / Integrations → API Keys** (never paste these keys into chat or commit them to Git):

1. **Merchant ID** (`MID-...`)
2. **Payment API Key** (used in the `api-key` header and to verify `x-kashier-signature` webhooks)
3. **Secret Key** (used in the `Authorization` header to create payment sessions)

Also confirm that **Card** and **Mobile Wallet** payment methods are enabled on your Kashier account.

## 2. Apply the database migration

Run the new SQL migration against your Supabase project (`qggmohpbanqugnmmqwnx`):

- File: `supabase/migrations/202612210001_kashier_payments.sql`
- Either run it with `supabase db push`, or open **Supabase Dashboard → SQL Editor**, paste the contents of `202612210001_kashier_payments.sql`, and click **Run**.

This migration:
- Adds Kashier tracking columns (`payment_provider`, `kashier_session_id`, `kashier_session_url`, `kashier_order_id`, `kashier_transaction_id`) to `payment_attempts`.
- Allows `'kashier_topup'` in `wallet_ledger` while preserving historical `'paymob_topup'` rows.
- Updates `begin_payment_attempt` and adds `attach_kashier_session` and `apply_kashier_callback` (`service_role` only).
- Revokes student execute access to `student_simulate_paymob_sandbox` so payments cannot be bypassed.

## 3. Add Supabase Edge Function secrets

In **Supabase Dashboard → Edge Functions → Secrets** (or via `supabase secrets set`), add:

| Secret name | Value |
| --- | --- |
| `KASHIER_MODE` | `test` (switch to `live` when ready for real payments) |
| `KASHIER_MERCHANT_ID` | Your Kashier `MID-...` |
| `KASHIER_API_KEY` | Your Kashier **Payment API Key** (matching the selected mode) |
| `KASHIER_SECRET_KEY` | Your Kashier **Secret Key** (matching the selected mode) |
| `APP_ORIGIN` | Your hosted site origin with no trailing slash (e.g. `https://your-site.example`) |

*(Keep `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and `SUPABASE_SERVICE_ROLE_KEY` available as provided by Supabase.)*

## 4. Deploy the Edge Functions

Using the Supabase CLI:

```powershell
supabase link --project-ref qggmohpbanqugnmmqwnx
supabase functions deploy create-kashier-session
supabase functions deploy kashier-webhook --no-verify-jwt
```

*(Note: `kashier-webhook` must have JWT verification **disabled** because Kashier calls it directly and authenticates using `x-kashier-signature`.)*

## 5. Register the webhook URL in Kashier (recommended)

Each payment session automatically sends `serverWebhook` to Kashier, and you should also add it in **Kashier Dashboard → Developers → Webhooks**:

```
https://qggmohpbanqugnmmqwnx.supabase.co/functions/v1/kashier-webhook
```

*(If you're testing locally in the browser, note that Kashier's redirect URL will still point to your `APP_ORIGIN` or browser origin — your Supabase webhook URL is always public HTTPS, so server-side confirmation works even when testing from `localhost`!)*

## 6. Test the flow

1. Sign in as an approved `@zewailcity.edu.eg` student.
2. Open **My wallet → Add money to wallet** and try **EGP 100** (or book a laundry slot using online payment).
3. You should be redirected to Kashier's hosted checkout page in **test mode**.
4. Complete the payment with Kashier's test card details from your dashboard.
5. Verify you return to `payment-result.html`, which polls `payment-status` and turns green once `kashier-webhook` confirms the transaction.
6. Check `payment_attempts`, `wallet_ledger` (`entry_type = 'kashier_topup'`), and `audit_events` (`action = 'kashier_payment_confirmed'`) in Supabase.

## 7. Going live

When test mode works end-to-end:
1. Replace `KASHIER_MERCHANT_ID` (if different), `KASHIER_API_KEY`, and `KASHIER_SECRET_KEY` with your **Live Mode** keys from Kashier.
2. Set `KASHIER_MODE` to `live`.
3. Set `APP_ORIGIN` to your production HTTPS domain.
4. Make one small real transaction and confirm it credits/confirms correctly.
