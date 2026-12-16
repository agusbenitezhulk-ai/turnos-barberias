# Multi-professional rollout — Phase 3 admin RPC contract

Status: draft only. This branch is not deployable until the SQL phases are reviewed,
tested on a development database, and the frontend cutover is completed.

## Required order

1. Pause booking writes (or put the app in maintenance mode) before Phase 1.
   Phase 1 adds/backfills `barber_id`; old writers do not know this column and
   would otherwise resume inserting NULL assignments as soon as Phase 1 commits.
2. Apply Phase 1 schema and verify the backfill/preflight.
3. Apply Phase 2 RPCs. Keep the existing frontend in place; do not expose the new
   booking endpoints yet.
4. Apply Phase 4 legacy compatibility immediately after Phase 2. This upgrades
   old booking writers to assign the default active professional. Keep writes
   paused until this phase commits and a smoke test confirms legacy booking paths.
5. Apply Phase 3 owner administration RPCs, then test the frontend against the
   development database. Only now enable professional selection and block tools.
6. Resume booking writes only after preflight confirms zero NULL/invalid assignments.
   Keep the old shop-wide unique index until every writer is migrated and all
   concurrency tests pass; replace it only in a separately reviewed final cutover.
Never apply the new frontend against production before its RPC phases exist.

## Owner administration RPCs

All calls use the existing RPC endpoint and the shop's private key.

| RPC | Purpose | Return |
| --- | --- | --- |
| `barber_professionals_public` | Public list of active professionals for customer selection | JSON array |
| `barber_professionals_panel` | List professionals and weekly hours | JSON array |
| `barber_professional_bookings_panel` | Owner agenda with assigned professional names | JSON array |
| `barber_professional_save` | Edit/activate/deactivate an existing professional (creation rejected) | bigint ID |
| `barber_professional_save_with_hours` | Create or update a professional and its full weekly schedule atomically | bigint ID |
| `barber_professional_hours_save` | Replace one professional's weekly schedule | void |
| `barber_professional_blocks` | List blocks in a date range | JSON array |
| `barber_professional_block_add` | Add full-day or partial-day block | bigint ID |
| `barber_professional_block_delete` | Delete a block owned by this shop | boolean |

### Weekly-hours payload

```json
[
  {"day_of_week":1,"opens":"09:00","closes":"18:00","active":true},
  {"day_of_week":2,"opens":"09:00","closes":"18:00","active":true}
]
```

PostgreSQL DOW is used: Sunday=0, Monday=1, ..., Saturday=6. One time range per
professional per day is supported in this iteration. Send an empty array to clear
the schedule. Days omitted from the array are closed. The public directory RPC
returns the active weekday numbers in `weekly_hours`; the customer calendar and
owner's manual-booking calendar use those individual days rather than the shop-wide
legacy day list.

### Block payload

Full day: `p_all_day=true`, `p_starts_at=null`, `p_ends_at=null`.

Partial day: `p_all_day=false` with a start and end time, where end is later than
start. Blocks are scoped to the professional and date.

## Frontend cutover requirements

- Customer booking flow must call `barber_professionals_public`, select a professional
  before displaying available times, then call `barber_slots_for` and `barber_book_for`.
- Owner manual booking must select a professional and call `barber_free_for` /
  `barber_add_for`.
- Owner panel must use `barber_professionals_panel` and
  `barber_professional_bookings_panel`, and provide create/edit/activate/deactivate,
  weekly schedule editing, and date-block management.
- Existing bookings should display their assigned professional after migration.
  The owner agenda reads `barber_professional_bookings_panel` for the professional
  name while leaving the legacy `barber_panel` response unchanged.
- Do not physically delete professionals with bookings. Deactivate them instead.
- The existing legacy `barber_panel` does not yet include professional labels;
  either extend it in a coordinated migration or add a professional-aware panel RPC.
- The customer frontend now stores successful booking tokens per shop in browser
  localStorage, displays a copyable recovery code, and supports “Mis turnos” for
  recovery, future cancellation, and post-visit ratings. This remains pending
  browser/database integration tests.

## Safety and known limitations

- The four SQL phase files are additive drafts; none has been executed on Supabase.
- The legacy unique index `barber.bookings_slot` still blocks same-time bookings
  across different professionals. Parallel booking is NOT enabled.
- Phase 3 validates shop ownership through `barber.auth` before reading or changing
  professional data. Do not expose raw tables to anon/authenticated clients.
- Before production, review function EXECUTE grants and add automated tests for
  cross-shop ID attempts, invalid schedules, invalid blocks, inactive professionals,
  and concurrent booking attempts.
- Test daylight/timezone behavior, slot duration, and overlap handling before release.

## Verificación estática del frontend (2026-12-16)

- Se extrajo el script inline de `index.html` y se compiló con el parser JavaScript de Node/V8 (`new Function`): sintaxis válida.
- Se revisaron los IDs HTML: no hay IDs duplicados y están presentes los controles de reserva, recuperación y listado de turnos.
- Se confirmó estáticamente que el frontend llama a `barber_mine`, `barber_client_cancel` y `barber_rate`, y que almacena tokens por slug de barbería.
- No hay workflow de GitHub Actions ejecutado para el último commit. No se ejecutó navegador, prueba end-to-end ni PostgreSQL descartable; por lo tanto, esto no equivale a una prueba funcional.

## Revisión técnica previa a pruebas (2026-12-16)

### Hallazgos que bloquean el corte a producción

- El índice parcial legado `barber.bookings_slot` sigue siendo único por `(shop_id, day, slot)`. Mientras exista, no se pueden reservar dos profesionales de la misma barbería para el mismo inicio de turno. No eliminarlo hasta migrar todos los escritores legacy y completar pruebas de regresión.
- Las RPC nuevas serializan escrituras por fila de profesional (`SELECT ... FOR UPDATE`). La simultaneidad entre profesionales solo se habilita al sustituir el índice legado y confirmar que **todos** los escritores asignan `barber_id` y respetan el mismo bloqueo.
- Las RPC de fase 2 generan slots con el tamaño global `shops.slot_min`. Si en el futuro se habilitan duraciones distintas por servicio, habrá que cambiar el algoritmo de solapamiento para usar la duración real de cada servicio.
- El frontend ya conserva el token devuelto por la reserva y ofrece recuperar, cancelar y calificar desde “Mis turnos”. Falta ejecutar pruebas de integración en navegador y base descartable.

### Protocolo de concurrencia requerido (en base descartable, nunca en producción)

1. Aplicar fases 1, 2 y 3 en una base de desarrollo con datos sintéticos.
2. Crear dos profesionales A y B con el mismo horario, un servicio activo y una fecha futura habilitada.
3. Antes del cutover del índice, verificar que el intento de reservar mismo día/hora para B cuando A ya tiene ese slot falla por el índice legado. Este resultado es esperado.
4. En una rama de prueba separada, sustituir el índice global por el índice parcial `(shop_id, barber_id, day, slot) WHERE NOT cancelled`, únicamente después de migrar todos los escritores.
5. Ejecutar dos llamadas concurrentes a `barber_book_for`: A y B, mismo día/hora. Deben terminar ambas correctamente y producir dos reservas con distinto `barber_id`.
6. Ejecutar dos llamadas concurrentes a `barber_book_for` para A, mismo día/hora. Solo una debe tener éxito; la otra debe recibir “Ese horario ya no está disponible” o conflicto equivalente.
7. Repetir las pruebas contra `barber_add_for` y probar una reserva pública concurrente con una carga manual para el mismo profesional.
8. Probar bloqueos completos/parciales, días sin horario, profesional desactivado, IDs de otro comercio, reservas canceladas y reservas históricas.
9. Ejecutar pruebas de regresión de todas las RPC legacy y revisar advisors de seguridad antes del release.

### Estado de validación

- Repositorio y rama inspeccionados; los cinco archivos de las fases 1–3 están presentes.
- Revisión estática de los contratos frontend/RPC completada.
- No se ejecutó SQL en Supabase; las funciones todavía no se han probado en PostgreSQL.
- No se ejecutaron pruebas concurrentes reales: requieren dos sesiones contra una base de desarrollo.
- No se modificó `main`, producción ni reservas reales.

## Preflight de cutover (solo lectura)

Se agregó `supabase/drafts/20261216_multi_barber_preflight_readonly.sql`.
Ejecutarlo únicamente en una base descartable/desarrollo después de aplicar las
fases 1–3. Contiene consultas SELECT para comprobar objetos, reservas sin
profesional, asignaciones cruzadas entre barberías, duplicados por profesional,
índices actuales, funciones públicas que escriben en `barber.bookings` y turnos
futuros asignados a profesionales inactivos.

El inventario de funciones es una ayuda de auditoría estática, no una prueba
completa: revisar también cualquier escritura mediante SQL dinámico, triggers,
jobs o integraciones externas. La consulta no modifica datos. No preparar ni
ejecutar el reemplazo del índice global hasta que todos los escritores hayan
sido revisados y las pruebas de concurrencia pasen.

## Compatibilidad de RPC legacy — Fase 4 (borrador)

Se agregó `supabase/drafts/20261216_multi_barber_phase4_legacy_compat.sql`.
Está pensado para aplicarse solo en una base de desarrollo después de las fases
1–3. Reemplaza manteniendo firmas/retornos las RPC legacy `barber_slots`,
`barber_free`, `barber_book`, `barber_add`, `barber_create` y `barber_save`.

- Los clientes antiguos que no envían profesional se dirigen al profesional
  activo de menor ID (el profesional principal inicial).
- Las reservas antiguas nuevas ya insertan explícitamente `barber_id`.
- Las barberías nuevas creadas por el onboarding legacy reciben profesional
  principal y horario semanal inicial.
- No se cambia ni elimina el índice global legacy; todavía no hay simultaneidad
  entre profesionales para el mismo horario.
- `barber_save` conserva el contrato de edición de perfil/servicios y duración
  global, pero deja de escribir días/horarios globales para no pisar agendas
  individuales. La pantalla ya indica que esos horarios se editan por profesional.
- Cancelación y calificación solo actualizan reservas existentes; no crean
  reservas ni cambian su asignación.

### Pruebas obligatorias para fase 4

1. Cliente antiguo: slots, reserva y token devuelto; confirmar que la reserva
   queda asignada al profesional principal.
2. Panel antiguo: disponibilidad y carga manual; confirmar el mismo mapeo.
3. Alta de barbería antigua: comprobar profesional principal y días/horarios.
4. Sin profesionales activos: las RPC legacy deben rechazar la reserva y no
   insertar datos.
5. Cliente nuevo: reserva explícita para A y B; antes del cutover, el índice
   global debe seguir bloqueando el mismo inicio de turno.
6. Cancelación/calificación de reservas históricas y regresión de contratos.
7. Revisar grants/ACL reales después de `CREATE OR REPLACE`; no asumir permisos.

### Hallazgos de auditoría de RPC legacy (solo lectura)

Se inspeccionaron las definiciones instaladas en Supabase mediante consultas
SELECT, sin modificar la base:

- Los dos escritores que insertan turnos por las rutas antiguas son
  `barber_book` y `barber_add`; ambos insertaban sin `barber_id`.
- `barber_create` crea barberías y el servicio inicial, pero no crea el
  profesional ni su horario. Fase 4 incorpora ese alta para nuevas barberías.
- `barber_cancel`, `barber_client_cancel` y `barber_rate` actualizan turnos
  existentes; no insertan ni cambian su asignación.
- `barber_save` cambia los horarios generales de la barbería, no las horas
  individuales. Su sincronización con agendas profesionales sigue pendiente
  para evitar sobrescribir horarios personalizados.
- Las RPC legacy consultadas tienen EXECUTE concedido a `anon` y
  `authenticated`. Es coherente con el flujo público actual, pero exige revisar
  validación interna, rate limiting y exposición antes del lanzamiento.
- No se debe asumir que la lista de funciones detecta SQL dinámico o escritores
  externos; revisar triggers, jobs e integraciones durante la validación final.

Esta auditoría fue de solo lectura sobre el proyecto Supabase conectado.
No se aplicaron fases, no se alteraron permisos ni se modificaron reservas.

## Correcciones de frontend y horario legacy

La revisión estática encontró y corrigió dos errores en el frontend:

- El panel de carga manual recibía `weekly_hours` como objetos
  (`{day_of_week, active, opens, closes}`) pero los trataba como números.
  Ahora transforma los días activos a números DOW antes de generar el calendario.
- El editor de horarios ahora respeta `active=false` al marcar los días.

También se alineó el formulario “Mi barbería” con el nuevo modelo:
- Los horarios globales ya no se editan desde el perfil general; se configuran
  dentro de cada profesional.
- La RPC legacy `barber_save` conserva la firma para clientes anteriores,
  actualiza perfil/servicios/duración global de slot, pero no sobrescribe
  `barber_weekly_hours` ni los días/horarios individuales.
- La duración de slot sigue siendo un parámetro global de la barbería en esta
  versión. Duraciones por servicio quedan fuera de alcance.

Estas son correcciones de código en la rama feature. No hubo prueba en navegador
ni ejecución de estas RPC en PostgreSQL.

## Sincronización de escrituras y revisión de permisos

- `barber_professional_save` ahora bloquea la fila del profesional antes de
  cambiar nombre/estado, para serializar activación/desactivación con reservas,
  bloqueos y cambios de horario.
- `barber_save` (fase 4) bloquea las filas de profesionales en orden estable
  antes de cambiar `slot_min`, evitando que un cambio global de duración se
  cruce con una reserva en curso.
- La validación de servicios en `barber_save` exige un array JSON y rechaza
  duración de turno ausente o fuera de rango.

Se agregó la revisión de permisos en
`docs/rpc-security-review.md`. El advisor actual marca 14 RPC legacy
SECURITY DEFINER accesibles por anon y authenticated. La aplicación web usa
el rol anon; no se revocaron permisos. Cualquier reducción de ACL debe
confirmar primero que no existan integraciones externas que dependan de
authenticated y probarse en desarrollo.

## Límites de reserva y permisos de RPC (revisión adicional)

- Las rutas públicas nuevas y legacy que crean reservas ahora usan el mismo
  advisory transaction lock por barbería antes de comprobar los límites de
  máximo 2 turnos futuros por teléfono y 20 reservas por hora. Esto evita que
  reservas concurrentes en profesionales distintos superen esos límites.
  El bloqueo es breve y se libera al terminar la transacción; serializa los
  inserts públicos del mismo local, no las agendas completas.
- Las fases 2 y 3 ahora revocan explícitamente EXECUTE de `PUBLIC` y
  `authenticated` en las nuevas RPC, y conceden EXECUTE a `anon` y
  `service_role`. Las funciones legacy mantienen sus ACL existentes.
- Se agregó `docs/multi-professional-test-plan.md` con escenarios funcionales,
  concurrencia, corte de índice, permisos y rollback. Es una especificación;
  todavía no se ejecutó contra PostgreSQL.
- La función de carga manual no aplica los límites antiabuso de reservas
  públicas, como ocurre con la carga manual legacy; sí conserva validación de
  horario y bloqueo por profesional.

No se habilita aún la simultaneidad entre profesionales. El índice único
global legado sigue vigente en la base conectada y en el plan de despliegue.


## Auditoría adicional de consistencia y tokens (2026-12-16)

- Se incorpora `barber_professional_save_with_hours` para guardar perfil y agenda semanal en una sola transacción; el frontend deja de ejecutar dos RPC separadas. El RPC de edición simple rechaza `NULL` para impedir altas sin agenda.
- La RPC de calificación legacy se ajusta en el borrador de fase 4 para aceptar solo la primera calificación (`stars IS NULL`).
- Los tokens siguen siendo credenciales bearer: quien posea el UUID puede consultar el turno y ejecutar las acciones permitidas. `barber_mine` limita la consulta a los primeros 20 tokens y filtra por slug y reservas no canceladas.
- Estas correcciones son borradores. No se aplicaron a producción ni se probaron contra PostgreSQL; ejecutar F30–F31 en una base descartable antes del despliegue.

## Auditoría de escritores y concurrencia (2026-12-16)

- Se inventariaron las funciones públicas de producción que escriben en `barber.bookings`: `barber_book`, `barber_add`, `barber_cancel`, `barber_client_cancel` y `barber_rate`. No se encontraron triggers de usuario en `barber.bookings`.
- Las dos funciones que crean reservas en producción todavía escriben sin `barber_id`; esto es consistente con que producción aún no recibió la fase 1. En la fase 4 propuesta, `barber_book` y `barber_add` asignan el profesional principal y bloquean su fila antes de validar disponibilidad e insertar.
- Las rutas nuevas `barber_book_for` y `barber_add_for` también bloquean la fila del profesional antes de validar e insertar. Cambios de agenda y creación/eliminación de bloqueos usan el mismo bloqueo por profesional.
- `barber_cancel` y `barber_client_cancel` solo cancelan; no crean reservas ni pueden causar doble asignación. Una cancelación concurrente puede hacer que una consulta de disponibilidad sea conservadora y rechace un slot que acaba de liberarse, pero no genera solapamiento.
- El índice actual en producción es global: `UNIQUE (shop_id, day, slot) WHERE NOT cancelled`. Es el freno que impide simultaneidad entre profesionales distintos. No se debe sustituir hasta tener desplegadas todas las funciones escritoras compatibles y pasar pruebas de concurrencia.
- El índice de destino deberá ser `UNIQUE (shop_id, barber_id, day, slot) WHERE NOT cancelled`, precedido por preflight que compruebe cero `barber_id IS NULL`, cero referencias cruzadas de shop, y cero duplicados activos por profesional/día/hora. La unicidad exacta por inicio no reemplaza las comprobaciones de solapamiento de duración que realizan las RPC.
- Auditoría de producción: el índice global existe; la tabla no tiene triggers de usuario y solo `postgres` tiene grants directos de tabla observados. El esquema de producción aún no tiene `barber_id`, por lo que no se ejecutó ninguna prueba de las RPC multi-profesional.
- La validación de agenda atómica ahora rechaza explícitamente valores JSON nulos o de tipo incorrecto en día/horarios antes de modificar filas.
- No se creó script de cutover ni se modificó producción: sin PostgreSQL de prueba no es seguro simular transacciones, locks, índices y carreras.


## Revisión de recuperación y calificaciones en producción (2026-12-16)

Se inspeccionaron las RPC instaladas, sin ejecutar escrituras:

- `barber_mine` recibe hasta 20 tokens, filtra por slug de barbería y no
  devuelve teléfono ni nombre del cliente.
- `barber_client_cancel` requiere el UUID bearer y solo cancela una reserva
  futura todavía activa.
- La RPC `barber_rate` instalada permite sobrescribir una calificación previa.
  La fase 4 propuesta ya cambia esto para aceptar solo la primera calificación;
  esa protección aún no está desplegada.
- El token es una credencial privada: quien lo posea puede consultar y realizar
  las acciones permitidas sobre el turno. No debe exponerse en URLs públicas,
  telemetría ni logs.
- No se encontró rate limiting en el cuerpo SQL de estas RPC. Verificar aparte
  si existe limitación en infraestructura antes de lanzar.

### Puerta de salida adicional

Antes de habilitar “Mis turnos” en producción, probar en entorno descartable:
token válido, token desconocido, token de otra barbería, token repetido,
cancelación de turno futuro, intento de cancelar turno pasado, calificación
repetida y dos calificaciones concurrentes. La primera calificación debe
prevalecer y el segundo intento debe fallar sin modificarla.

La auditoría confirmó que el esquema real aún no contiene `barber_id` ni las
tablas multi-profesional; por tanto, no hay entorno productivo donde validar
las nuevas RPC. No se aplicó ningún cambio.


## Validación estática automatizada

Se agregó `.github/workflows/static-validation.yml` y
`scripts/validate-static.mjs` para revisar en cada push a la rama feature y en
pull requests hacia `main`:

- Sintaxis de los scripts JavaScript inline de `index.html`.
- IDs HTML duplicados.
- Presencia de las RPC multi-profesional requeridas en los borradores.
- Grant explícito de la RPC de guardado atómico.
- Protección de calificación única.
- Ausencia de sentencias `DROP` en las fases 2–4.

El workflow quedó configurado, pero GitHub todavía no reporta una ejecución ni
checks para los commits revisados. Por eso no se considera una validación CI
exitosa. Esta comprobación estática tampoco sustituye parser PostgreSQL,
pruebas de integración, navegador ni concurrencia.


## Integridad referencial compuesta

Fase 1 ahora define una FK compuesta desde
`bookings(shop_id, barber_id)` hacia `barbers(shop_id, id)`. Esto impide que
una reserva se vincule a un profesional de otra barbería incluso si un futuro
escritor omite una validación de alcance. `barber_id` sigue nullable durante
el rollout, por lo que la FK no bloquea las reservas legacy antes del cutover.


## Deployment sequencing hazard found in review (2026-12-16)

Phase 1 backfills existing rows, but the legacy booking RPCs do not populate
`barber_id` until Phase 4. If booking writes resume after Phase 1 and before
Phase 4, new bookings can be inserted with a NULL professional. Therefore the
deployment sequence explicitly pauses booking writes across this interval,
applies Phase 2 then Phase 4, verifies the preflight, and only then resumes.
Phase 3 block administration is enabled after legacy writers are compatible so
its conflict checks cannot miss a newly-created legacy booking with NULL
`barber_id`. This is a release requirement, not merely a test recommendation.


## Coordinación de configuración global y reservas (revisión 2026-12-16)

Se agregó un advisory transaction lock por local, con la clave `barber-shop-config:<shop_id>`:

- Las RPC de reserva pública y carga manual adquieren el lock compartido antes del lock de profesional y antes de consultar `slot_min`. La creación de bloqueos también adquiere ese lock porque comprueba conflictos usando `slot_min`. Las reservas de distintos profesionales siguen siendo compatibles entre sí.
- `barber_save`, que puede cambiar `slot_min`, adquiere el lock exclusivo antes de bloquear profesionales y actualizar el local.
- `barber_professional_save_with_hours` adquiere el mismo lock exclusivo antes de crear/editar al profesional y reemplazar sus horarios. Así una nueva fila profesional no puede aparecer después del barrido de locks de `barber_save` y escapar a la coordinación.
- Orden común: lock de configuración y luego lock de profesional. El lock anti-abuso público por local sigue separado y se toma después de validar el slot; no reemplaza el lock de configuración.

Esto corrige una carrera potencial identificada en revisión estática. Sigue siendo un diseño pendiente de validar con PostgreSQL real: ejecutar F38/C17/C19 y las pruebas de deadlock/concurrencia antes del despliegue. No se aplicó a producción.
