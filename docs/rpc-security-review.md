# RPC security review — draft

Status: production remains unchanged. Draft phases 2 and 3 now contain explicit ACL statements for new RPCs; these have not been applied.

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

These functions are not installed in production. Draft phases 2 and 3 now
revoke EXECUTE from PUBLIC/authenticated and grant only anon/service_role.
Verify the exact ACLs in development after applying; do not rely on defaults.

## Release gate

No ACL change has been applied to production. Before any deployment, confirm
that integrations do not require authenticated access, verify the draft ACLs
in development, and review Supabase advisor results. Legacy RPC ACLs remain
unchanged in the current draft.

## Advisor recheck (2026-12-16)

The live Supabase security advisor still reports 14 legacy `SECURITY DEFINER`
functions executable by both `anon` and `authenticated`. This includes
public booking, token-based customer actions and owner-key RPCs. The `anon`
access is required by the current browser app; the `authenticated` grants are
not used by the inspected frontend and should be considered for revocation
only after checking external clients. No ACL changes were made.

The advisor also reports four RLS-enabled tables in the private `barber`
schema with no policies (`admins`, `bookings`, `services`, `shops`). These
tables are accessed by the app through schema-qualified `SECURITY DEFINER`
RPCs; before changing policies or grants, verify that the schema is not
exposed and that no direct table grants exist. The advisor item is informational,
not evidence that those rows are currently public.

The new atomic profile-and-hours RPC and one-time rating change exist only in
the branch drafts. They are not present in production.
