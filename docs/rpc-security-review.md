# RPC security review — draft

Status: review only. No grants or function permissions have been changed.

## Current production observation (read-only)

The connected Supabase project's security advisor reports 14
`SECURITY DEFINER` functions executable by both `anon` and
`authenticated`. A read-only ACL query confirmed explicit EXECUTE entries for
those roles; this is not merely the PostgreSQL default PUBLIC grant.

The app frontend currently calls the REST RPC endpoint with its public
publishable key and does not use Supabase Auth sign-in. Therefore the intended
browser caller is `anon`. Removing `anon` would break public booking and
owner-key workflows. Removing `authenticated` appears compatible with the
current frontend, but must be checked against any external integrations or
future authenticated clients before rollout.

## Legacy RPC classification

| RPC | Intended browser access | Protection / purpose |
| --- | --- | --- |
| `barber_shop`, `barber_list`, `barber_slots` | anon | Public shop/catalog/availability |
| `barber_book` | anon | Public booking; validates service, slot, phone and limits |
| `barber_client_cancel`, `barber_mine`, `barber_rate` | anon | Bearer token operations; token must remain secret |
| `barber_create` | anon | Requires administrator bootstrap code |
| `barber_login` | anon | Resolves shop from private key; rate limiting should be added |
| `barber_add`, `barber_free`, `barber_cancel`, `barber_panel`, `barber_save` | anon | Owner operations validate shop key through `barber.auth` |

All are SECURITY DEFINER and must keep an empty `search_path`, schema-qualified
object references, strict input validation, and shop/token scoping.

## Proposed policy for the app

- Keep EXECUTE for `anon` on RPCs that the browser calls with the publishable
  key. Do not expose direct table grants for the private `barber` schema.
- Revoke EXECUTE from `authenticated` only after confirming there are no
  external clients or planned authenticated flows depending on it.
- Revoke EXECUTE from PostgreSQL `PUBLIC` explicitly on all new functions;
  grant only the roles required by the app (`anon`, `service_role`, and
  optionally `authenticated` if a real use case is established).
- Add rate limiting / abuse controls for `barber_login`, `barber_create`,
  `barber_book`, and token endpoints before public launch.
- Treat booking tokens and owner keys as bearer secrets. Do not log or expose
  them in public responses.
- Re-run Supabase security advisors after any ACL migration.

## New multi-professional RPCs

The browser requires anon access to:
- Public: `barber_professionals_public`, `barber_slots_for`,
  `barber_book_for`.
- Owner-key protected: `barber_professionals_panel`,
  `barber_professional_save`, `barber_professional_hours_save`,
  `barber_professional_blocks`, `barber_professional_block_add`,
  `barber_professional_block_delete`, `barber_professional_bookings_panel`,
  `barber_free_for`, `barber_add_for`.

These functions are not installed in production. Their grants must be explicit
in the reviewed deployment migration; do not rely on PostgreSQL defaults.

## Release gate

No ACL change is included in the current rollout. First confirm that the app
and all integrations use only anon/service_role, then prepare a separate
migration with exact function signatures. Verify browser flows and advisor
results in development before applying to production.
