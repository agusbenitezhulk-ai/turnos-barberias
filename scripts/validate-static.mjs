import { readFileSync } from "node:fs";

const html = readFileSync("index.html", "utf8");
const read = (path) => readFileSync(path, "utf8");
const errors = [];

const ids = [...html.matchAll(/\bid=["']([^"']+)["']/g)].map((m) => m[1]);
const seen = new Set();
for (const id of ids) {
  if (seen.has(id)) errors.push("ID HTML duplicado: " + id);
  seen.add(id);
}

const scripts = [...html.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/gi)]
  .map((m) => m[1])
  .filter((source) => source.trim());
if (!scripts.length) errors.push("No se encontró JavaScript inline para validar.");
for (const [index, source] of scripts.entries()) {
  try {
    new Function(source);
  } catch (error) {
    errors.push("JavaScript inline #" + (index + 1) + ": " + error.message);
  }
}

const phase1 = read("supabase/drafts/20261216_multi_barber_phase1.sql");
const phase2 = read("supabase/drafts/20261216_multi_barber_phase2_rpcs.sql");
const phase3 = read("supabase/drafts/20261216_multi_barber_phase3_admin.sql");
const phase4 = read("supabase/drafts/20261216_multi_barber_phase4_legacy_compat.sql");
if (!/foreign key \(shop_id, barber_id\)\s+references barber\.barbers\(shop_id, id\)/i.test(phase1)) {
  errors.push("Falta la FK compuesta que impide reservas con profesionales de otra barbería.");
}
const required = [
  ["barber_slots_for", phase2],
  ["barber_free_for", phase2],
  ["barber_book_for", phase2],
  ["barber_add_for", phase2],
  ["barber_professional_save_with_hours", phase3],
  ["barber_professional_bookings_panel", phase3],
];
for (const [name, source] of required) {
  if (!source.includes("function public." + name + "(")) {
    errors.push("RPC requerida ausente en borrador: " + name);
  }
}
if (!/grant execute on function public\.barber_professional_save_with_hours\([^;]+ to anon, service_role;/i.test(phase3)) {
  errors.push("Falta grant explícito de la RPC de guardado atómico.");
}
if (!/and stars is null/i.test(phase4)) {
  errors.push("La fase 4 no protege la calificación contra sobrescrituras.");
}
const lockShared = "pg_advisory_xact_lock_shared";
const lockExclusive = "pg_advisory_xact_lock";
const functionBody = (source, name) => {
  const start = source.indexOf("function public." + name + "(");
  if (start < 0) return "";
  const end = source.indexOf("$function$;", start);
  return end < 0 ? source.slice(start) : source.slice(start, end);
};
for (const [name, source] of [
  ["barber_book_for", phase2],
  ["barber_add_for", phase2],
  ["barber_book", phase4],
  ["barber_add", phase4],
  ["barber_professional_block_add", phase3],
]) {
  if (!functionBody(source, name).includes(lockShared) ||
      !functionBody(source, name).includes("barber-shop-config:")) {
    errors.push(name + " debe tomar el lock compartido de configuración antes de validar disponibilidad.");
  }
}
for (const [name, source] of [
  ["barber_professional_save_with_hours", phase3],
  ["barber_save", phase4],
]) {
  if (!functionBody(source, name).includes(lockExclusive) ||
      !functionBody(source, name).includes("barber-shop-config:")) {
    errors.push(name + " debe tomar el lock exclusivo de configuración.");
  }
}

if (/drop\s+(?:index|table|column|schema)/i.test(phase2 + phase3 + phase4)) {
  errors.push("Se encontró una operación DROP en los borradores de RPC.");
}

const atomicSave = functionBody(phase3, "barber_professional_save_with_hours");
const hoursSave = functionBody(phase3, "barber_professional_hours_save");
if (!atomicSave.includes("active_days = 0") || !hoursSave.includes("active_days = 0")) {
  errors.push("Las RPC de horarios deben rechazar profesionales sin días activos.");
}
if (!html.includes("Seleccioná al menos un día de atención.")) {
  errors.push("El formulario debe impedir guardar profesionales sin días activos.");
}

if (errors.length) {
  console.error("Validación estática fallida:");
  for (const error of errors) console.error("- " + error);
  process.exit(1);
}
console.log("Validación estática OK: " + scripts.length + " script(s), " + ids.length + " ID(s), RPC y guardas SQL.");
