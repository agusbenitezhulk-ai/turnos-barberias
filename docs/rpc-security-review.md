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


## Auditoría de tokens y calificaciones en producción (solo lectura, 2026-12-16)

Se consultaron las definiciones instaladas de `barber_mine`,
`barber_client_cancel` y `barber_rate`, además de sus permisos:

- `barber_mine(p_slug, p_tokens)` filtra por slug, limita el array a sus
  primeros 20 elementos y excluye reservas canceladas. Devuelve datos mínimos
  de turno, servicio, estado temporal y calificación; no devuelve nombre ni
  teléfono del cliente.
- `barber_client_cancel(p_token)` solo cancela la reserva no cancelada cuyo
  token coincide y cuya fecha/hora aún es futura. El token UUID actúa como
  credencial bearer; no se requiere sesión de usuario.
- La definición instalada de `barber_rate` permite actualizar `stars`
  repetidamente para un turno pasado. Esto significa que un segundo envío
  puede sobrescribir la primera calificación en producción. La versión de
  fase 4 agrega `stars IS NULL` y rechaza el segundo intento, pero sigue
  siendo un borrador no desplegado.
- Las tres RPC tienen EXECUTE para `anon` y `authenticated` (además de
  postgres/service_role). La aplicación inspeccionada usa el flujo anon.
- No se observó control de frecuencia dentro de las definiciones SQL de estas
  tres RPC. Esto no demuestra ausencia de controles externos en infraestructura;
  se debe verificar cualquier rate limiting en Edge/CDN antes del lanzamiento.

Controles operativos recomendados:
- Tratar el UUID como secreto: no incluirlo en URLs, analítica, logs propios ni
  mensajes públicos; mostrarlo solo al cliente y permitir copiarlo.
- Mantener validación de UUID en el cliente como ayuda de UX, sin considerarla
  una barrera de seguridad del servidor.
- En pruebas, confirmar que un token de una barbería no devuelve turnos de otra,
  que un token inválido no revela datos y que cancelar un turno no permite
  volver a consultarlo como activo.
- No revocar ACL legacy hasta confirmar que no hay consumidores externos.

La consulta fue de solo lectura. No se modificaron funciones, ACL, reservas ni
datos de producción.


## Integridad referencial profesional–barbería (borrador, 2026-12-16)

La revisión estática detectó que la primera versión de fase 1 referenciaba
`barber.barbers(id)` desde `bookings.barber_id`, pero no imponía en la base
que `bookings.shop_id` coincidiera con el local dueño del profesional.
Se cambió el borrador a una FK compuesta
`(shop_id, barber_id) -> barbers(shop_id, id)`. Esto hace que PostgreSQL
rechace una asignación cruzada aunque una futura RPC omita accidentalmente el
filtro por barbería. La restricción permite `barber_id IS NULL` durante la
migración aditiva, porque la columna se mantiene nullable hasta completar el
cutover.

Cambio realizado solo en el SQL versionado de la rama; no aplicado a Supabase.


## Direct table exposure recheck (2026-12-16, read-only)

A live privilege query confirmed that `anon` and `authenticated` have no `USAGE` privilege on schema `barber`, and neither role has direct `SELECT` privilege on `barber.bookings` or `barber.shops`. This supports the current model in which browser access goes through schema-qualified RPCs rather than direct table reads. The PostgREST exposed-schema setting was not returned by the SQL session, so this does not replace checking the dashboard's Data API schema configuration. No production privileges or data were changed.
