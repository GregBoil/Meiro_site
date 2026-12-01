# QPay — production readiness (2026-12-01)
DO NOT apply staging baseline or staging test migrations to production. Production catalog and main remain untouched.

## Current gateway blocker
Real 100 MNT invoice: after five minutes the gateway still returns paid=false, invoice_status=OPEN (observed 11:24–11:28 UB). Keep reservation; no DELETE; no inferred expiry. Obtain provider confirmation of terminal unpaid state and late-payment window. Complete real paid, closed-browser and near-expiry tests before release.

## Staging changes
Create function v15 preserves HTTPS logo metadata. Do not render external images until exact trusted hosts are verified and CSP is updated. Reconcile v12 logs bounded status. Admin list and audit RPCs require authenticated admin and aal2. QPay tables deny direct client access. Trigger helper privilege hardening SQL:
```sql
revoke execute on function public.meiro_qpay_audit_actor_snapshot() from public, anon, authenticated;
grant execute on function public.meiro_qpay_audit_actor_snapshot() to service_role;
```

## Production migration plan (not executable yet)
1. Back up live schema/data and compare production schema with staging; never replay baseline. Generate incremental migrations for order idempotency, reservation fields, payment tables, indexes, transactional RPCs, request budget, leases, reconciliation, audit and permissions. Review dependencies and test against a fresh production-schema clone.
2. Exclude mock RPCs, test users, fixed 100 MNT guard, staging URLs, staging-only UI and test secrets. Replace test-only creation authorization with verified customer authorization and server-calculated amount; keep real invoice gate disabled until approval.
3. Configure production-only gateway credentials, callback URL/domain, cron secret and Vault; deploy functions disabled for new invoices, validate auth and callback signatures. Schedule reconciliation with production URL. Verify existing payments remain reconcilable if new creation is disabled.
4. Require passing CI, real payment scenarios, role tests, stock invariants, admin incident review, mobile rendering, and provider expiry semantics. Verify no mock payment path is accessible. Review leaked-password protection and rotate exposed staging credentials.
5. Only with explicit release approval, deploy frontend and enable creation. Monitor payment errors, unresolved invoices, stock and callback logs. Rollback by disabling new invoice creation, preserving reconciliation and payment records; do not reverse stock or drop payment tables blindly.

## CI and audit limits
GitHub connector exposes PR-triggered runs only; latest push run must be checked in Actions. Security advisor reports intentional server-only RLS tables without policies, SECURITY DEFINER RPC warnings (QPay admin RPCs have internal MFA checks), and disabled leaked-password protection. Existing non-QPay RPCs require separate review. No production migration has been applied.
