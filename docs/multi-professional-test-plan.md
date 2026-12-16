# Multi-professional test plan

Status: test specification only. These tests have NOT been executed. Run only on
a disposable Supabase project/database populated with synthetic data.

## Preconditions

1. Create one test shop with two active professionals A and B.
2. Give both professionals identical weekday hours, and create one active service.
3. Use a date within the next 14 days, a valid future slot, and synthetic phone
   numbers. Confirm the test database has all four SQL phases applied.
4. Keep the original shop-wide unique index for the first set of tests.

## Functional tests

| ID | Scenario | Expected result |
| --- | --- | --- |
| F01 | Public professional list | Only active professionals are returned; no owner secrets |
| F02 | A and B have different weekdays | Customer calendar changes when professional changes |
| F03 | Disabled weekday | No public or owner slots are returned that day |
| F04 | Full-day block | No slots are returned for that professional/date |
| F05 | Partial block | Only slots overlapping the block are removed |
| F06 | Block overlaps an existing booking | Block creation is rejected |
| F07 | Schedule edit with duplicate DOW | Rejected; previous schedule remains intact |
| F08 | Schedule edit with close <= open | Rejected; previous schedule remains intact |
| F09 | Inactive professional | Public availability and booking are rejected |
| F10 | Cross-shop professional ID | Owner RPC rejects the ID |
| F11 | Legacy customer booking | Assigned to active professional with smallest ID |
| F12 | Legacy manual booking | Assigned to same default professional |
| F13 | New shop onboarding | Initial professional and default weekly hours are created |
| F14 | Save shop profile/services | Existing individual professional schedules remain unchanged |

## Concurrency tests

Run each pair from two independent database sessions, synchronized with a
barrier so the RPC calls overlap in time.

| ID | Session A | Session B | Expected result |
| --- | --- | --- | --- |
| C01 | Book A at 10:00 | Book A at 10:00 | Exactly one succeeds |
| C02 | Book A at 10:00 | Book B at 10:00 | Before index cutover: one fails on legacy global unique index |
| C03 | After test-only index cutover, book A at 10:00 | Book B at 10:00 | Both succeed |
| C04 | Book A at 10:00 | Manual-add A at 10:00 | Exactly one succeeds |
| C05 | Block A at 10:00–11:00 | Book A at 10:00 | One operation wins; no overlapping booking/block state |
| C06 | Edit A weekly hours | Book A using old schedule | Operations serialize; no booking outside committed schedule |
| C07 | Deactivate A | Book A | Operations serialize; no booking accepted after deactivation commits |
| C08 | Same phone books A and B concurrently, already has 1 future booking | Both attempts | At most one new booking succeeds; limit of 2 is preserved |
| C09 | 19 recent shop bookings exist | Two public bookings at different professionals | At most one new booking succeeds; shop limit of 20 is preserved |
| C10 | Different professionals, different slots | Concurrent public bookings | Both can complete; per-shop anti-abuse lock is short-lived |

The shop-scoped advisory lock intentionally serializes public booking inserts
briefly so the existing per-phone and per-shop anti-abuse limits cannot be
bypassed by booking different professionals concurrently. Per-professional row
locks continue to protect schedule, block, and overlap checks.

## Index cutover test

Do not run against production. In a separate disposable database:
1. Verify every booking writer inserts a valid `barber_id`.
2. Verify no active booking has NULL or cross-shop `barber_id`.
3. Verify no duplicate active (shop, professional, day, start-time) tuples.
4. Replace the global index with a partial unique index on
   `(shop_id, barber_id, day, slot) WHERE NOT cancelled`.
5. Run C01–C10 again.
6. Test interval overlap, not only equal start times (e.g. a 10:00 booking
   lasting 45 minutes against a 10:30 request).
7. Confirm cancelled bookings do not reserve a slot and historical bookings
   remain assigned.

## Rollback checklist

- Stop frontend rollout and restore the previous frontend build.
- Keep the global unique index in place unless the full cutover has passed.
- Do not delete professional rows or booking rows as rollback cleanup.
- If a test-only index cutover fails, restore the original global unique index
  after checking for cross-professional duplicate slots.
- Revert only the draft migration in the disposable database; never replay
  destructive rollback SQL against production without a separately reviewed plan.
- Verify booking counts, cancellation states, tokens and professional IDs
  before and after rollback.

## RPC permissions

After applying phases 2 and 3 in development, verify:
- New RPCs are executable by `anon` and `service_role`.
- New RPCs are not executable by `PUBLIC` or `authenticated`.
- Existing legacy RPC ACLs are unchanged.
- The Supabase security advisor no longer flags new multi-professional RPCs as
  PUBLIC-executable; legacy warnings are reviewed separately.

## Current verification status

- Static review only; no PostgreSQL parser/test database is available in this
  workflow.
- No concurrency test has been run.
- No SQL from these draft files has been applied to the connected production
  project.

## Additional regression cases from static review

| ID | Scenario | Expected result |
| --- | --- | --- |
| F15 | Change a professional's weekly hours after future bookings already exist | Existing bookings remain unchanged; the schedule update must not silently cancel or move them. The owner UI should make any now-out-of-hours bookings visible for manual resolution. |
| F16 | Save weekly hours with an invalid `active` value or malformed time | The RPC rejects the entire change; the previously saved weekly schedule remains intact. |
| F17 | Add a partial block outside the professional's opening hours | The block may be stored, but it must not create availability or alter existing bookings. |
| F18 | Add two overlapping blocks for the same professional/date (partial/partial, full-day/partial, partial/full-day) | The second overlapping block is rejected; non-overlapping partial blocks on the same date are accepted. |
| F19 | Deactivate the default professional while another professional remains active | Legacy booking and availability RPCs route to the lowest-ID remaining active professional. |
| F20 | Deactivate the only active professional | Public professional list is empty; legacy and professional-specific booking attempts fail safely. |
| F21 | Create a new professional | The form defaults to the shop's existing days and opening/closing times; the owner can adjust them before saving. |
| F22 | Open the block calendar around midnight in Argentina while the device uses UTC | The block range starts on the shop's local date and does not omit today or include an unintended previous/next day. |

| ID | Session A | Session B | Expected result |
| --- | --- | --- | --- |
| C11 | Save a new weekly schedule for A | Add a block for A | Both operations serialize on A's professional row; the final state reflects a complete committed order, never a partial schedule. |
| C12 | Delete a block for A | Book A in the formerly blocked interval | The booking may succeed only if the block deletion commits first and all other availability checks pass. |
| C13 | Change shop-wide slot length | Book a slot for any professional | The operations serialize through professional row locks; no booking is accepted using a mixed old/new slot length. |

| C14 | Two concurrent overlapping block creations for A/date | Both requests | Exactly one succeeds; the second sees the committed block and is rejected. |
| C15 | Legacy `barber_book` and new `barber_book_for` concurrently use the same phone at different professionals, with one existing future booking | Both requests | At most one succeeds; the shared shop advisory lock preserves the two-booking limit across both RPC paths. |
| C16 | Legacy and new public booking RPCs concurrently run when 19 bookings were created in the last hour | Both requests | At most one succeeds; the shared shop advisory lock preserves the 20-per-hour limit across both RPC paths. |

These are additional specifications only. They have not been executed. In particular,
F15 requires the owner agenda to surface bookings that no longer fit the edited
weekly schedule; it must never silently alter customer reservations.

## Customer booking recovery and self-service

| ID | Scenario | Expected result |
| --- | --- | --- |
| F23 | Customer books through the professional-aware flow | The RPC UUID token is stored under a shop-specific browser key and shown with a copy action only after a successful booking. |
| F24 | Customer refreshes or reopens the same shop on the same browser | Stored tokens are loaded and active bookings appear in “Mis turnos”. |
| F25 | Customer opens the shop on another device and pastes a valid reservation token | The matching active booking appears; tokens from another shop do not return booking details. |
| F26 | Customer cancels a future booking from “Mis turnos” | The bearer-token cancellation RPC cancels only that booking; it disappears from the active list. |
| F27 | Customer rates a completed booking | A 1–5 star rating is saved once the booking is in the past; future bookings cannot be rated. |
| F28 | Customer enters a malformed or unknown recovery token | No booking details are shown and the rest of the customer's stored tokens remain usable. |
| F29 | Customer has more than 20 stored codes | Only the newest 20 tokens are sent to the existing barber_mine RPC, matching its server-side limit. |

Recovery codes are bearer credentials: anyone who obtains a code may be able to
view the associated booking and perform the allowed customer actions. The frontend
stores them in browser localStorage scoped by shop slug and offers manual recovery
for another device. Clearing browser storage removes the local copy, so customers
must retain the displayed/copied code. These behaviors are specified in the
frontend but still require browser and database integration tests.


- F30 — Guardado atómico de profesional y horarios: enviar un horario inválido; la operación completa debe fallar y no crear ni modificar el profesional ni borrar su agenda anterior. Reintentar con datos válidos y comprobar que perfil y agenda quedan guardados juntos.
- F37 — Intentar crear un profesional llamando al RPC de edición con `p_barber_id = NULL`: debe rechazarse; las altas solo se permiten mediante el RPC atómico que guarda también los horarios.
- F31 — Calificación inmutable: calificar un turno pasado; un segundo intento con otra puntuación debe rechazarse y la puntuación original debe mantenerse.

- C14 — Escritor legacy vs escritor nuevo: una reserva mediante `barber_book` y otra mediante `barber_book_for` para el mismo profesional/día/hora deben dejar solo una reserva activa.
- C15 — Carga manual vs reserva pública: `barber_add_for` y `barber_book_for` para el mismo profesional/día/hora deben dejar solo una reserva activa.
- C16 — Cancelación concurrente: si un turno se cancela mientras otro cliente consulta disponibilidad, el resultado puede ser conservador; nunca debe permitir dos reservas solapadas.
- C17 — Simultaneidad entre profesionales: después del reemplazo del índice global, dos reservas en el mismo shop/día/hora con profesionales distintos deben poder confirmarse.
- F32 — Agenda JSON nula/malformada: enviar `day_of_week: null`, `opens: null` o `closes: null`; la RPC debe rechazar la operación y conservar intacta la agenda anterior.


## Token y calificación: pruebas de seguridad adicionales

| ID | Escenario | Resultado esperado |
| --- | --- | --- |
| F33 | Consultar con token UUID válido de otra barbería | No se devuelve ningún dato; el slug limita la consulta al local solicitado. |
| F34 | Calificar dos veces el mismo turno pasado | El primer valor queda guardado; el segundo intento se rechaza y no lo sobrescribe. |
| F35 | Cancelar un turno futuro y volver a consultar con el mismo token | El turno cancelado deja de aparecer en la lista activa. |
| F36 | Intentar cancelar con token inválido, desconocido o de otro turno | No se modifica ninguna reserva ni se revela información. |
| C18 | Dos sesiones califican simultáneamente el mismo turno con valores distintos | Exactamente una actualización tiene éxito; la calificación guardada no cambia después. |

Estado: especificaciones añadidas, no ejecutadas. En producción la definición
actual de `barber_rate` aún permite sobrescribir `stars`; F34/C18 requieren
aplicar primero el borrador fase 4 en una base descartable.


## Rollback and recovery tests

| ID | Scenario | Expected result |
| --- | --- | --- |
| R01 | Phase 1 backfill in disposable DB | Booking count and all existing booking fields remain identical; only `barber_id` is populated. |
| R02 | Phase 1 preflight detects null/cross-shop assignments | Release aborts; no index cutover is attempted. |
| R03 | New index build fails while legacy index remains | Legacy protection remains active; old application path continues to work. |
| R04 | Application rollback after additive phases | Previous frontend/RPC path works while additive schema remains inert; bookings are not deleted or rewritten. |
| R05 | Rollback after parallel bookings have been accepted | Booking writers are paused; cross-professional same-slot collisions are identified and manually resolved before recreating the legacy global index. |
| R06 | Restore from pre-release backup into isolated project | Booking count, tokens, cancellation state and stable booking fields reconcile with the pre-release snapshot. |
| R07 | Legacy index recreation attempted while collisions remain | Operation is blocked/fails safely; no automatic appointment cancellation or deletion is performed. |

All R01–R07 are specifications only and must be rehearsed against a disposable
database using the same PostgreSQL major version before production approval.


| R08 | Insertar o actualizar una reserva con `shop_id` de un local y `barber_id` de otro | La FK compuesta rechaza la operación; no se crea ni modifica una reserva. |


| R09 | Booking write attempted during the Phase 1-to-Phase 4 migration window | Maintenance gate prevents writes; if the gate is bypassed, preflight detects NULL `barber_id` and release remains blocked. |
| R10 | Enable Phase 3 block administration before Phase 4 legacy writer compatibility | Release procedure blocks this order; no block tools are exposed until all writers assign a professional. |


### Configuración global y altas concurrentes

- **F38 — Cambio de `slot_min` frente a alta profesional:** `barber_save` y `barber_professional_save_with_hours` usan el lock exclusivo de configuración del local. Una alta no puede quedar invisible al cambio de duración ni guardar una agenda contra una configuración mezclada.
- **C17 — Reservas simultáneas frente a cambio de `slot_min`:** reservas en profesionales distintos adquieren el lock compartido del local y pueden coexistir; un cambio de `slot_min` espera a que terminen. Una reserva iniciada después del cambio valida slots con la nueva duración. Verificar también el orden de locks y ausencia de deadlocks.

- **C19 — Crear bloqueo frente a cambio de `slot_min`:** ambas operaciones se serializan mediante el lock de configuración del local. Si el bloqueo entra primero, el cambio espera; si el cambio entra primero, el bloqueo valida contra la nueva duración. No debe aceptarse una franja que se superponga con un turno por usar una duración obsoleta.

- **F40 — Agenda sin días activos:** crear/editar con `p_hours=[]` o con todos los días `active=false` debe rechazarse sin modificar profesional ni horarios. El formulario debe pedir seleccionar al menos un día. Un payload con `active` no booleano también debe rechazarse.
