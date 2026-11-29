# Rebuild Meiro QPay staging

Never run this procedure against production (cwjekeqgizuzpuskkaua). Use a fresh disposable Supabase project to validate replay; existing staging is uiszpsemvkneeykhonzj. The 22 archived migrations are historical staging migrations, not a production upgrade plan. They include mock checkout and the 100 MNT guard.

1. Review the baseline for Supabase-managed objects and apply migrations in chronological order on a fresh project. Do not replay on an existing populated database. Verify RLS, grants, triggers, constraints and RPCs. Replay has not yet been tested.
2. Create public product-images bucket, 10 MB maximum, MIME image/jpeg, image/png, image/webp. Create dedicated staging customer/admin accounts, configure admin profile and MFA, seed isolated test catalog and zero delivery fee. Do not copy production customer data.
3. Configure frontend staging URL and publishable key. Keep real invoice mode disabled by default. Never expose service role or gateway secrets in frontend.
4. Configure Edge Function secrets QPAY_API_KEY, QPAY_CALLBACK_SECRET, QPAY_MERCHANT_ID, QPAY_BANK_CODE, QPAY_ACCOUNT_NUMBER, QPAY_IBAN, QPAY_ACCOUNT_NAME, QPAY_CALLBACK_URL (new project's HTTPS callback endpoint, no order suffix), QPAY_CRON_SECRET (random 32-byte hex), QPAY_TEST_USER_ID (dedicated test user), QPAY_ENABLE_REAL_INVOICES=false. Obtain gateway approval for new callback domain and any IP requirements. Never commit values.
5. Deploy QPay create, status, callback, cancel, reconcile, admin-status and admin-cancel functions from this branch, with gateway JWT verification disabled only because each handler performs its own authentication (user JWT, HMAC or cron secret). Do not deploy diagnostic endpoints.
6. Create Vault secret qpay_cron_secret with same value as QPAY_CRON_SECRET through dashboard. Verify exactly one secret exists without displaying its value. Run the following SQL only on the new staging project, replacing PROJECT_REF. Check no existing job of this name before scheduling.

```sql
select cron.schedule('meiro-qpay-reconcile','* * * * *', $job$
select net.http_post(
 url:='https://PROJECT_REF.supabase.co/functions/v1/qpay-reconcile',
 headers:=jsonb_build_object('Content-Type','application/json','x-cron-secret',(select decrypted_secret from vault.decrypted_secrets where name='qpay_cron_secret')),
 body:='{}'::jsonb,timeout_milliseconds:=55000);
$job$);
```

7. Verify cron job active and HTTP 200 with no pending invoices. Run npm ci, npm run build, node --test tests/qpay-*.test.mjs. Run tests/qpay-integration.sql only on isolated staging with required fixture data; verify rollback. Test real concurrent connections separately. Do not enable real invoices without explicit approval.
8. Production rollout requires a separate reviewed migration set excluding baseline replay, mock checkout, staging amount guard and staging-specific configuration. Gateway expiry and post-cancellation check semantics remain unresolved.
