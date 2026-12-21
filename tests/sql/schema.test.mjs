// Prova dello schema Supabase su PostgreSQL incorporato (PGlite): permessi, RLS, regole del servizio.
// Uso: npm run test:sql   (i PIN qui sono di prova: quelli veri non vanno mai nel repository)
import { PGlite } from '@electric-sql/pglite';
import { readFileSync } from 'node:fs';

const schemaPath = process.argv[2] ?? new URL('../../supabase/schema.sql', import.meta.url).pathname;
const db = new PGlite();

const stubs = `
create role anon nologin;
create role authenticated nologin;
create schema auth;
create table auth.users (id uuid primary key, email text, is_anonymous boolean default true);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
grant usage on schema auth to anon, authenticated;
grant execute on function auth.uid() to anon, authenticated;
grant usage on schema public to anon, authenticated;
create publication supabase_realtime;
`;

let failures = 0;
const ok = (cond, msg) => {
  if (!cond) {
    failures++;
    console.log('FAIL', msg);
  } else console.log('ok  ', msg);
};
async function expectError(promise, code, msg) {
  try {
    await promise;
    ok(false, `${msg} (nessun errore, atteso ${code})`);
  } catch (e) {
    ok(String(e.message).startsWith(code), `${msg} → ${e.message}`);
  }
}

process.on('uncaughtException', (e) => {
  console.log('ERRORE', e.message);
  process.exit(1);
});
process.on('unhandledRejection', (e) => {
  console.log('ERRORE', e?.message ?? e);
  process.exit(1);
});

await db.exec(stubs);
await db.exec(readFileSync(schemaPath, 'utf8'));
await db.exec(`grant select on all tables in schema public to anon, authenticated;`);
await db.exec(readFileSync(schemaPath, 'utf8')); // rieseguibile
ok(true, 'schema eseguito due volte senza errori');

const PIN_R = '4711';
const PIN_D = '9090';
const DEV_R = '11111111-0000-4000-8000-000000000001';
const DEV_D = '11111111-0000-4000-8000-000000000002';
const STRANGER = '11111111-0000-4000-8000-000000000003';
const DEV_R2 = '11111111-0000-4000-8000-000000000004';
await db.exec(`insert into auth.users (id) values ('${DEV_R}'),('${DEV_D}'),('${STRANGER}'),('${DEV_R2}');`);

async function as(role, uid, sql, params = []) {
  await db.exec(`reset role; select set_config('request.jwt.claim.sub', '${uid ?? ''}', false); set role ${role};`);
  try {
    return await db.query(sql, params);
  } finally {
    await db.exec('reset role;');
  }
}
const one = async (role, uid, sql, params) => (await as(role, uid, sql, params)).rows[0];

// --- PIN iniziali (solo dall'SQL Editor)
await expectError(as('authenticated', STRANGER, `select public.shuttle_admin_set_pin('reception', '1234')`), 'permission denied', 'PIN iniziale non impostabile dall’app');
await db.query(`select public.shuttle_admin_set_pin('reception', $1)`, [PIN_R]);
await db.query(`select public.shuttle_admin_set_pin('autista', $1)`, [PIN_D]);
const stored = (await db.query(`select pin_hash from public.shuttle_access`)).rows.map((r) => r.pin_hash);
ok(stored.every((h) => h.length === 64 && h !== PIN_R && h !== PIN_D), 'PIN salvati solo come hash');
await expectError(db.query(`select public.shuttle_admin_set_pin('autista', $1)`, [PIN_R]), 'non_valida:Ogni PIN deve essere diverso', 'PIN uguali per reception e autista rifiutati');
for (const bad of ['123', '12345', '471193', '12a4']) {
  await expectError(db.query(`select public.shuttle_admin_set_pin('autista', $1)`, [bad]), 'non_valida:Il PIN deve avere 4 cifre', `PIN «${bad}» rifiutato (servono 4 cifre)`);
}
await expectError(db.query(`select public.shuttle_admin_set_pin('autista', '5678', 21)`), 'non_valida:Al massimo 20 PIN per ruolo', 'oltre 20 PIN per ruolo: rifiutato');

// --- Accesso staff con PIN
ok((await one('authenticated', DEV_R, `select public.shuttle_staff_login('0000') j`)).j.error === 'pin_errato', 'PIN errato rifiutato');
await expectError(as('anon', null, `select public.shuttle_staff_login($1) j`, [PIN_R]), 'permission denied', 'senza sessione anonima di Supabase non si entra');
ok((await one('authenticated', DEV_R, `select public.shuttle_staff_login($1) j`, [PIN_R])).j.role === 'reception', 'PIN reception → ruolo reception');
ok((await one('authenticated', DEV_D, `select public.shuttle_staff_login($1) j`, [PIN_D])).j.role === 'autista', 'PIN autista → ruolo autista');
ok((await one('authenticated', DEV_R, `select role from public.shuttle_staff`)).role === 'reception', 'il dispositivo legge solo il proprio ruolo');
for (let i = 0; i < 5; i++) await as('authenticated', STRANGER, `select public.shuttle_staff_login('0001')`);
ok((await one('authenticated', STRANGER, `select public.shuttle_staff_login($1) j`, [PIN_R])).j.error === 'troppi_tentativi', 'blocco dopo 5 PIN errati sullo stesso dispositivo');

// --- Impostazioni e camere
const s0 = await one('authenticated', DEV_R, `select rooms, guest_access from public.shuttle_settings`);
ok(JSON.stringify(s0.rooms) === JSON.stringify(['101', '102', '103', '105', '107', '108', '119', '121', '122']) && s0.guest_access === 'camere_occupate', 'camere Hartmann e accesso «camere occupate» di base');
await expectError(as('authenticated', DEV_D, `select * from public.shuttle_save_settings('{"seats":7}'::jsonb)`), 'non_autorizzato', 'autista non modifica le impostazioni');

const tomorrow = (await db.query(`select (public.shuttle_today() + 1)::text as d`)).rows[0].d;

// --- Ospite con il numero di camera
ok((await one('anon', null, `select public.shuttle_guest_login('105') j`)).j.error === 'camera_non_attiva', 'camera senza ospiti in casa: accesso negato');
await as('authenticated', DEV_R, `select public.shuttle_sync_rooms($1::jsonb, true)`, [
  JSON.stringify([
    { room: '105', reservationId: 'res-105-a', persons: 2, validUntil: tomorrow },
    { room: '107', reservationId: 'res-107-a', persons: 3, validUntil: tomorrow },
  ]),
]);
await expectError(as('authenticated', DEV_D, `select public.shuttle_sync_rooms('[]'::jsonb, true)`), 'non_autorizzato', 'autista non allinea le camere');
const login = (await one('anon', null, `select public.shuttle_guest_login(' 105 ') j`)).j;
ok(!!login.token && login.room === '105' && login.persons === 2, 'ospite entra con il numero di camera (camera in casa)');
ok((await one('anon', null, `select public.shuttle_guest_login('999') j`)).j.error === 'camera_non_attiva', 'camera inesistente rifiutata');

await expectError(as('anon', null, `select public.shuttle_guest_create_ride($1::uuid, $2::date, '09:00', 'andata', 'seceda', 2, null, false)`, [login.token, tomorrow]), 'non_valida:condizioni_non_accettate', 'condizioni obbligatorie per l’ospite');
const ride = (await one('anon', null, `select public.shuttle_guest_create_ride($1::uuid, $2::date, '09:15', 'andata', 'seceda', 2, '  sci  ', true) j`, [login.token, tomorrow])).j;
ok(ride.status === 'richiesta' && ride.destination_name === 'Seceda' && ride.note === 'sci' && !('reservation_id' in ride), 'ospite crea corsa (senza esporre reservation_id)');
ok((await db.query(`select reservation_id from public.shuttle_rides where id = $1`, [ride.id])).rows[0].reservation_id === 'res-105-a', 'corsa legata alla prenotazione Slope');

// RLS
ok((await one('anon', null, `select count(*)::int c from public.shuttle_rides`)).c === 0, 'anonimo non legge le tabelle');
ok((await one('authenticated', STRANGER, `select count(*)::int c from public.shuttle_rides`)).c === 0, 'sessione senza PIN valido non legge le corse');
ok((await one('authenticated', DEV_D, `select count(*)::int c from public.shuttle_rides`)).c === 1, 'autista legge le corse');
await expectError(as('authenticated', DEV_D, `update public.shuttle_rides set status='completata'`), 'permission denied', 'scrittura diretta bloccata');
await expectError(as('authenticated', DEV_R, `select * from public.shuttle_access`), 'permission denied', 'hash dei PIN non leggibili dall’app');

// --- Autista
// Conferma di lettura: l'autista apre il viaggio (07/12/2026).
ok((await one('authenticated', DEV_R, `select public.shuttle_driver_mark_read(array[$1::uuid]) n`, [ride.id])).n === 0, 'la reception non segna letta la corsa');
ok((await one('anon', null, `select public.shuttle_guest_rides($1::uuid) j`, [login.token])).j[0].read_at === null, 'prima della lettura l’ospite non vede la conferma');
ok((await one('authenticated', DEV_D, `select public.shuttle_driver_mark_read(array[$1::uuid]) n`, [ride.id])).n === 1, 'l’autista apre il viaggio: corsa letta');
ok((await one('authenticated', DEV_D, `select public.shuttle_driver_mark_read(array[$1::uuid]) n`, [ride.id])).n === 0, 'letta una volta sola');
const seenRide = (await one('anon', null, `select public.shuttle_guest_rides($1::uuid) j`, [login.token])).j[0];
ok(seenRide.read_at && seenRide.status === 'richiesta', 'l’ospite vede l’ora di lettura, la corsa resta da confermare');
ok((await db.query(`select count(*)::int c from public.shuttle_ride_events where ride_id = $1 and kind = 'letta' and actor = 'autista'`, [ride.id])).rows[0].c === 1, 'nel registro: vista dall’autista');
await expectError(as('authenticated', STRANGER, `select public.shuttle_driver_mark_read(array[$1::uuid])`, [ride.id]), 'non_autorizzato', 'senza PIN non si segna nulla');
await expectError(as('authenticated', DEV_D, `select * from public.shuttle_driver_done($1::uuid)`, [ride.id]), 'stato_non_valido', '«Fatto» richiede prima la conferma di lettura');
let r = await one('authenticated', DEV_D, `select * from public.shuttle_driver_message($1::uuid, 'sette_minuti')`, [ride.id]);
ok(r.status === 'confermata' && r.read_at, 'messaggio «7 minuti» = conferma di lettura');
r = await one('authenticated', DEV_D, `select * from public.shuttle_driver_message($1::uuid, 'arrivato')`, [ride.id]);
const firstArrived = String(r.arrived_at);
await expectError(as('anon', null, `select public.shuttle_guest_cancel_ride($1::uuid, $2::uuid)`, [login.token, ride.id]), 'stato_non_valido', 'ospite non cancella dopo l’arrivo dell’autista');
r = await one('authenticated', DEV_D, `select * from public.shuttle_driver_message($1::uuid, 'traffico')`, [ride.id]);
ok(String(r.arrived_at) === firstArrived && r.status === 'sul_posto', '«Sono arrivato» avvia l’attesa, altri messaggi non la azzerano');
await expectError(as('authenticated', DEV_D, `select * from public.shuttle_driver_no_show($1::uuid)`, [ride.id]), 'attesa_in_corso', 'no-show bloccato prima di 5 minuti');
await db.query(`update public.shuttle_rides set arrived_at = now() - interval '5 minutes 1 second' where id = $1`, [ride.id]);
r = await one('authenticated', DEV_D, `select * from public.shuttle_driver_no_show($1::uuid)`, [ride.id]);
ok(r.status === 'no_show' && r.charge_decision === 'da_valutare', 'no-show dopo 5 minuti, addebito da valutare');
await expectError(as('authenticated', DEV_D, `select * from public.shuttle_set_charge($1::uuid, 'addebitare')`, [ride.id]), 'non_autorizzato', 'l’autista non decide l’addebito');
ok((await one('authenticated', DEV_R, `select * from public.shuttle_set_charge($1::uuid, 'addebitare')`, [ride.id])).charge_decision === 'addebitare', 'reception decide l’addebito');
const evs = (await as('authenticated', DEV_R, `select kind, actor from public.shuttle_ride_events where ride_id = $1 order by id`, [ride.id])).rows;
ok(evs.map((e) => `${e.kind}:${e.actor}`).join(',') === 'creata:ospite,letta:autista,messaggio:autista,messaggio:autista,messaggio:autista,no_show:autista,addebito:reception', 'registro eventi completo');

// --- L'ospite cancella una corsa già confermata: resta nel registro come cancellata dall'ospite
const rc = (await one('anon', null, `select public.shuttle_guest_create_ride($1::uuid, $2::date, '10:30', 'andata', 'monte-pana', 2, null, true) j`, [login.token, tomorrow])).j;
await as('authenticated', DEV_D, `select * from public.shuttle_driver_message($1::uuid, 'sette_minuti')`, [rc.id]);
const cc = (await one('anon', null, `select public.shuttle_guest_cancel_ride($1::uuid, $2::uuid) j`, [login.token, rc.id])).j;
ok(cc.status === 'annullata' && cc.cancelled_by === 'ospite', 'ospite cancella una corsa già confermata');
const cev = (await as('authenticated', DEV_R, `select kind, actor from public.shuttle_ride_events where ride_id = $1 order by id`, [rc.id])).rows.map((e) => `${e.kind}:${e.actor}`).join(',');
ok(cev === 'creata:ospite,messaggio:autista,annullata:ospite', 'cancellazione registrata nello storico');

// --- Il mezzo è uno solo: viaggi alla stessa ora da posti diversi
const guestRide = (time, dir, dest, persons) =>
  as('anon', null, `select public.shuttle_guest_create_ride($1::uuid, $2::date, $3::time, $4, $5, $6, null, true) j`, [login.token, tomorrow, time, dir, dest, persons]);
ok((await guestRide('16:00', 'ritorno', 'seceda', 2)).rows[0].j.status === 'richiesta', 'ritorno da Seceda alle 16:00');
await expectError(guestRide('16:00', 'ritorno', 'monte-pana', 2), 'non_valida:orario_occupato', 'stessa ora da un altro impianto: rifiutata');
const login107 = (await one('anon', null, `select public.shuttle_guest_login('107') j`)).j;
const otherRide = (time, dir, dest, persons) =>
  as('anon', null, `select public.shuttle_guest_create_ride($1::uuid, $2::date, $3::time, $4, $5, $6, null, true) j`, [login107.token, tomorrow, time, dir, dest, persons]);
await expectError(otherRide('16:10', 'ritorno', 'seceda', 2), 'non_valida:orario_occupato', 'stesso impianto 10 minuti dopo: rifiutata (si viaggia insieme alle 16:00)');
// Doppie prenotazioni (21/12/2026): la stessa camera non prenota due volte lo stesso viaggio.
await expectError(guestRide('16:00', 'ritorno', 'seceda', 2), 'non_valida:gia_prenotata', 'stessa camera, stesso viaggio: doppione rifiutato');
await expectError(guestRide('16:15', 'ritorno', 'seceda', 2), 'non_valida:gia_prenotata', 'stessa camera, stesso impianto 15 minuti dopo: doppione rifiutato');
await expectError(as('authenticated', DEV_R, `select * from public.shuttle_reception_create_ride('105', null, null, $1::date, '16:00', 'ritorno', 'seceda', 2, null)`, [tomorrow]), 'non_valida:Doppia prenotazione', 'doppione rifiutato anche alla reception');
await expectError(guestRide('15:50', 'andata', 'alpe-di-siusi', 2), 'non_valida:orario_occupato', 'andata dall’hotel 10 minuti prima: rifiutata');
// Ritorno già prenotato: altre persone sullo stesso viaggio le aggiunge solo la reception, al massimo 8 in tutto.
await expectError(otherRide('16:00', 'ritorno', 'seceda', 3), 'non_valida:orario_occupato', 'ritorno già prenotato: l’ospite non si aggiunge (solo la reception)');
const recJoin = (room, persons) => one('authenticated', DEV_R, `select * from public.shuttle_reception_create_ride($3, null, null, $1::date, '16:00', 'ritorno', 'seceda', $2, null)`, [tomorrow, persons, room]);
ok((await recJoin('107', 3)).status === 'richiesta', 'la reception aggiunge persone allo stesso ritorno');
await expectError(recJoin('109', 4), 'non_valida:Viaggio pieno', 'stesso viaggio oltre gli 8 posti: rifiutato anche alla reception');
ok((await recJoin('109', 3)).status === 'richiesta', 'la reception arriva a 8 persone sullo stesso ritorno');
await expectError(recJoin('110', 1), 'non_valida:Viaggio pieno', 'nona persona sul ritorno: rifiutata');
ok((await guestRide('16:20', 'ritorno', 'monte-pana', 2)).rows[0].j.status === 'richiesta', 'altro impianto a 20 minuti di distanza: ammessa');
// All'andata (dall'hotel) l'ospite si aggiunge a un viaggio già previsto solo verso lo stesso impianto (07/12/2026).
ok((await one('authenticated', DEV_R, `select * from public.shuttle_reception_create_ride('108', null, null, $1::date, '14:30', 'andata', 'seceda', 2, null)`, [tomorrow])).status === 'richiesta', 'andata della reception alle 14:30');
ok((await guestRide('14:30', 'andata', 'seceda', 1)).rows[0].j.status === 'richiesta', 'andata: l’ospite si aggiunge al viaggio dall’hotel verso lo stesso impianto');
await expectError(guestRide('14:30', 'andata', 'alpe-di-siusi', 1), 'non_valida:orario_occupato', 'andata alla stessa ora verso un altro impianto: rifiutata');
await expectError(guestRide('14:40', 'andata', 'alpe-di-siusi', 1), 'non_valida:orario_occupato', 'andata verso un altro impianto 10 minuti dopo: rifiutata');
const busy = (await one('anon', null, `select public.shuttle_guest_busy($1::uuid, $2::date) j`, [login.token, tomorrow])).j;
ok(JSON.stringify(busy) === JSON.stringify([{ time: '14:30', pickup: 'hotel>seceda', persons: 3 }, { time: '16:00', pickup: 'riservato:seceda', persons: 8 }, { time: '16:20', pickup: 'riservato:monte-pana', persons: 2 }]), `viaggi del giorno per l’ospite, senza camere (ritorni riservati): ${JSON.stringify(busy)}`);
ok((await db.query(`select public.shuttle_trip_problem($1::date, '14:30', 'andata', 'alpe-di-siusi', 1, 'reception') p`, [tomorrow])).rows[0].p === 'orario_occupato', 'per la reception è un conflitto da confermare (nell’app chiede conferma prima di salvare)');
await expectError(as('authenticated', DEV_R, `select * from public.shuttle_save_settings('{"seats":9}'::jsonb)`), 'non_valida:I posti sul mezzo vanno da 1 a 8', 'posti sul mezzo: al massimo 8');
const forced = await one('authenticated', DEV_R, `select * from public.shuttle_reception_create_ride('103', null, null, $1::date, '16:05', 'ritorno', 'col-raiser', 2, null)`, [tomorrow]);
ok(forced.status === 'richiesta', 'la reception può inserire anche un viaggio in conflitto (decide lei, la pagina avvisa)');
await as('authenticated', DEV_R, `select * from public.shuttle_save_settings('{"pickupGapMinutes":0}'::jsonb)`);
ok((await guestRide('16:10', 'ritorno', 'alpe-di-siusi', 1)).rows[0].j.status === 'richiesta', 'tempo tra viaggi a 0: controllo spento');
ok((await one('anon', null, `select public.shuttle_guest_settings($1::uuid) j`, [login.token])).j.pickupGapMinutes === 0, 'l’ospite riceve il tempo tra viaggi');
await as('authenticated', DEV_R, `select * from public.shuttle_save_settings('{"pickupGapMinutes":20}'::jsonb)`);
await expectError(guestRide('12:30', 'andata', 'seceda', 2), 'non_valida:fuori_orario_servizio', 'pausa 11:30–14:00: orario fuori servizio');
const gs = (await one('anon', null, `select public.shuttle_guest_settings($1::uuid) j`, [login.token])).j;
ok(gs.pauseStart === '11:30' && gs.pauseEnd === '14:00' && gs.taxiName === 'Taxi Fleur' && gs.taxiPhone === '+39 335 63 45 264', 'l’ospite riceve pausa e taxi per il fuori orario');

// --- Cambio ospite nella stessa camera e partenza anticipata
await as('authenticated', DEV_R, `select public.shuttle_sync_rooms($1::jsonb, true)`, [JSON.stringify([{ room: '105', reservationId: 'res-105-b', persons: 1, validUntil: tomorrow }])]);
await expectError(as('anon', null, `select public.shuttle_guest_rides($1::uuid)`, [login.token]), 'sessione_scaduta', 'nuovo ospite in camera: la sessione del precedente si chiude');
ok((await db.query(`select count(*)::int c from public.shuttle_stays where room='105' and revoked_at is null`)).rows[0].c === 1, 'un solo soggiorno attivo per camera');
ok((await db.query(`select revoked_at is not null x from public.shuttle_stays where reservation_id='res-107-a'`)).rows[0].x === true, 'prenotazione sparita dalle presenze: camera chiusa');
const login2 = (await one('anon', null, `select public.shuttle_guest_login('105') j`)).j;
ok(login2.persons === 1, 'il nuovo ospite entra con il numero di camera');

// --- Abilitazione manuale e modalità «tutte le camere»
await expectError(as('authenticated', DEV_R, `select * from public.shuttle_enable_room('999', 2, $1::date)`, [tomorrow]), 'non_valida:Camera non presente', 'camera fuori elenco non abilitabile');
const man = await one('authenticated', DEV_R, `select * from public.shuttle_enable_room('103', 2, $1::date)`, [tomorrow]);
ok(man.source === 'manuale' && man.reservation_id === null, 'reception abilita una camera a mano');
await as('authenticated', DEV_R, `select public.shuttle_sync_rooms($1::jsonb, false)`, [JSON.stringify([{ room: '103', reservationId: 'res-103-a', persons: 2, validUntil: tomorrow }])]);
ok((await db.query(`select source, reservation_id from public.shuttle_stays where id = $1`, [man.id])).rows[0].reservation_id === 'res-103-a', 'la presenza arrivata dopo completa la camera abilitata a mano senza chiuderla');
await as('authenticated', DEV_R, `select * from public.shuttle_save_settings('{"guestAccess":"tutte_le_camere"}'::jsonb)`);
ok(!!(await one('anon', null, `select public.shuttle_guest_login('122') j`)).j.token, 'modalità «tutte le camere»: si entra anche senza presenza');
await as('authenticated', DEV_R, `select * from public.shuttle_save_settings('{"guestAccess":"camere_occupate","rooms":["101","102","103","105","107","108","119","121","122","201"]}'::jsonb)`);
ok((await db.query(`select jsonb_array_length(rooms) n from public.shuttle_settings`)).rows[0].n === 10, 'reception aggiunge una camera all’elenco');
await expectError(as('authenticated', DEV_R, `select * from public.shuttle_save_settings('{"rooms":[]}'::jsonb)`), 'non_valida:Indica almeno una camera', 'elenco camere vuoto rifiutato');

// --- Cambio PIN, dispositivi, scollegamento
await one('authenticated', DEV_R2, `select public.shuttle_staff_login($1) j`, [PIN_R]);
const devs = (await one('authenticated', DEV_R, `select public.shuttle_staff_devices() j`)).j;
ok(devs.find((d) => d.role === 'reception').count === 2 && devs.find((d) => d.role === 'autista').count === 1, 'reception vede i dispositivi collegati per ruolo');
await expectError(as('authenticated', DEV_D, `select public.shuttle_set_pin('autista', '1357')`), 'non_autorizzato', 'l’autista non cambia i PIN');
await expectError(as('authenticated', DEV_R, `select public.shuttle_set_pin('autista', $1)`, [PIN_R]), 'non_valida:Ogni PIN deve essere diverso', 'PIN autista uguale alla reception rifiutato');
await as('authenticated', DEV_R, `select public.shuttle_set_pin('autista', '1357')`);
ok((await one('authenticated', DEV_D, `select count(*)::int c from public.shuttle_rides`)).c === 0, 'cambio PIN autista: il dispositivo dell’autista viene scollegato');
ok((await one('authenticated', DEV_D, `select public.shuttle_staff_login('1357') j`)).j.role === 'autista', 'l’autista rientra con il nuovo PIN');
ok((await one('authenticated', DEV_R, `select public.shuttle_disconnect('reception') n`)).n === 1, 'reception scollega gli altri dispositivi reception (non sé stessa)');
ok((await one('authenticated', DEV_R, `select count(*)::int c from public.shuttle_staff`)).c === 1, 'la reception che scollega resta collegata');
await as('authenticated', DEV_D, `select public.shuttle_staff_logout()`);
ok((await one('authenticated', DEV_D, `select count(*)::int c from public.shuttle_rides`)).c === 0, 'blocca: il dispositivo esce');

// --- Più autisti, ognuno con il suo PIN (slot 1, 2, 3…)
const DRV2 = '33333333-0000-4000-8000-000000000002';
const DRV3 = '33333333-0000-4000-8000-000000000003';
await db.exec(`insert into auth.users (id) values ('${DRV2}'), ('${DRV3}');`);
await db.query(`select public.shuttle_admin_set_pin('autista', '2486', 2)`);
await db.query(`select public.shuttle_admin_set_pin('autista', '3597', 3)`);
await expectError(db.query(`select public.shuttle_admin_set_pin('autista', '2486', 3)`), 'non_valida:Ogni PIN deve essere diverso', 'due autisti con lo stesso PIN rifiutati');
const drvLogin2 = (await one('authenticated', DRV2, `select public.shuttle_staff_login('2486') j`)).j;
ok(drvLogin2.role === 'autista' && drvLogin2.slot === 2, `2486 → Autista 2 (${JSON.stringify(drvLogin2)})`);
ok((await one('authenticated', DEV_D, `select public.shuttle_staff_login('1357') j`)).j.slot === 1, 'il PIN cambiato senza numero è dell’Autista 1');
ok((await one('authenticated', DRV3, `select public.shuttle_staff_login('3597') j`)).j.slot === 3, '3597 → Autista 3');
ok((await one('authenticated', DRV2, `select public.shuttle_role() r`)).r === 'autista', 'l’Autista 2 ha i permessi dell’autista');
const devs3 = (await one('authenticated', DEV_R, `select public.shuttle_staff_devices() j`)).j;
const drvSlots = devs3.find((d) => d.role === 'autista').slots;
ok(devs3.find((d) => d.role === 'autista').count === 3 && drvSlots.map((s) => `${s.slot}:${s.pinSet}:${s.count}`).join(',') === '1:true:1,2:true:1,3:true:1', `dispositivi per autista: ${JSON.stringify(drvSlots)}`);
ok(devs3.every((d) => d.pinDigits === null), 'nessun avviso «PIN corto»: tutti i PIN hanno 4 cifre');
await as('authenticated', DEV_R, `select public.shuttle_set_pin('autista', '4827', 2)`);
ok((await one('authenticated', DRV2, `select public.shuttle_role() r`)).r === null && (await one('authenticated', DRV3, `select public.shuttle_role() r`)).r === 'autista', 'nuovo PIN Autista 2: scollegato solo lui');
await expectError(as('authenticated', DEV_D, `select public.shuttle_pin_delete('autista', 3)`), 'non_autorizzato', 'l’autista non cancella PIN');
await as('authenticated', DEV_R, `select public.shuttle_pin_delete('autista', 3)`);
ok((await one('authenticated', DRV3, `select public.shuttle_staff_login('3597') j`)).j.error === 'pin_errato', 'Autista 3 tolto: il suo PIN non entra più');
ok((await one('authenticated', DEV_R, `select public.shuttle_disconnect('autista', 1) n`)).n === 1, 'scollega solo l’Autista 1');

// --- Gestione dei PIN dalla reception (pagina «PIN dello staff»)
const pins = async () => (await one('authenticated', DEV_R, `select public.shuttle_pins_list() j`)).j;
const p0 = await pins();
ok(p0.map((p) => `${p.role}${p.slot}`).join(',') === 'reception1,autista1,autista2' && p0.find((p) => p.role === 'reception').mine === true && !JSON.stringify(p0).includes('hash'), `elenco PIN senza hash, con il PIN di chi guarda: ${JSON.stringify(p0.map((p) => [p.role, p.slot, p.mine]))}`);
const added = (await one('authenticated', DEV_R, `select public.shuttle_pin_save('autista', null, '6060', 'Mario') j`)).j;
ok(added.slot === 3, `nuovo PIN autista: primo numero libero (${added.slot})`);
const addedR = (await one('authenticated', DEV_R, `select public.shuttle_pin_save('reception', null, '7171', 'Anna') j`)).j;
ok(addedR.role === 'reception' && addedR.slot === 2, 'seconda persona della reception con il suo PIN');
await expectError(as('authenticated', DEV_R, `select public.shuttle_pin_save('autista', null, '7171', 'Doppio')`), 'non_valida:Ogni PIN deve essere diverso', 'PIN già usato da un altro: rifiutato');
await expectError(as('authenticated', DEV_R, `select public.shuttle_pin_save('autista', null, '606', 'Corto')`), 'non_valida:Il PIN deve avere 4 cifre', '3 cifre: rifiutato');
await expectError(as('authenticated', DEV_R, `select public.shuttle_pin_save('autista', null, '', 'Senza')`), 'non_valida:Il PIN deve avere 4 cifre', 'nuovo PIN vuoto: rifiutato');
const DRV4 = '33333333-0000-4000-8000-000000000004';
await db.exec(`insert into auth.users (id) values ('${DRV4}');`);
const mario = (await one('authenticated', DRV4, `select public.shuttle_staff_login('6060') j`)).j;
ok(mario.role === 'autista' && mario.slot === 3 && mario.label === 'Mario', `il nuovo autista entra con il suo PIN e il suo nome (${JSON.stringify(mario)})`);
await as('authenticated', DEV_R, `select public.shuttle_pin_save('autista', 3, '', 'Mario Rossi')`);
ok((await pins()).find((p) => p.role === 'autista' && p.slot === 3).label === 'Mario Rossi' && (await one('authenticated', DRV4, `select public.shuttle_role() r`)).r === 'autista', 'cambio solo del nome: PIN e dispositivo restano');
await as('authenticated', DEV_R, `select public.shuttle_pin_save('autista', 3, '6161', 'Mario Rossi')`);
ok((await one('authenticated', DRV4, `select public.shuttle_role() r`)).r === null, 'nuovo PIN: il dispositivo con il PIN vecchio esce');
ok((await one('authenticated', DRV4, `select public.shuttle_staff_login('6161') j`)).j.slot === 3, 'si rientra con il PIN nuovo');
await expectError(as('authenticated', DEV_R, `select public.shuttle_pin_delete('reception', 1)`), 'non_valida:Non puoi cancellare il PIN con cui sei entrato', 'non si cancella il proprio PIN');
await as('authenticated', DEV_R, `select public.shuttle_pin_delete('reception', 2)`);
const DRV5 = '33333333-0000-4000-8000-000000000005';
await db.exec(`insert into auth.users (id) values ('${DRV5}');`);
ok((await one('authenticated', DRV5, `select public.shuttle_staff_login('7171') j`)).j.error === 'pin_errato', 'PIN cancellato: non entra più');
await db.query(`select public.shuttle_admin_set_pin('reception', '7272', 2)`);
await db.query(`delete from public.shuttle_staff where role = 'reception' and slot = 1`);
const DEV_R3 = '33333333-0000-4000-8000-000000000006';
await db.exec(`insert into auth.users (id) values ('${DEV_R3}');`);
await as('authenticated', DEV_R3, `select public.shuttle_staff_login('7272')`);
await as('authenticated', DEV_R3, `select public.shuttle_pin_delete('reception', 1)`);
await expectError(as('authenticated', DEV_R3, `select public.shuttle_pin_delete('reception', 2)`), 'non_valida:Non puoi cancellare il PIN con cui sei entrato', 'ultimo PIN reception: non si cancella');
// Codice Pushover e autista di turno (07/12/2026)
const pins3 = async () => (await one('authenticated', DEV_R3, `select public.shuttle_pins_list() j`)).j;
const PUSH_KEY = 'uQiRzpo4DXghDmr9QzzfQu27cmVRsG';
await expectError(as('authenticated', DEV_R3, `select public.shuttle_pin_set_push('autista', 1, 'corto')`), 'non_valida:Il codice Pushover', 'codice Pushover scritto male rifiutato');
ok((await one('authenticated', DEV_R3, `select public.shuttle_pin_set_push('autista', 1, $1) j`, [' ' + PUSH_KEY + ' '])).j.push === true, 'codice Pushover salvato (spazi tolti)');
const pp = await pins3();
ok(pp.find((p) => p.role === 'autista' && p.slot === 1).push === true && pp.find((p) => p.role === 'autista' && p.slot === 2).push === false, 'elenco: chi ha Pushover');
ok(!JSON.stringify(pp).includes(PUSH_KEY), 'il codice Pushover non torna mai nell’elenco');
await expectError(as('authenticated', DEV_R3, `select public.shuttle_pin_set_push('autista', 19, $1)`, [PUSH_KEY]), 'non_valida:PIN non trovato', 'codice per un PIN che non c’è: rifiutato');
await expectError(as('authenticated', DEV_D, `select public.shuttle_pin_set_push('autista', 1, $1)`, [PUSH_KEY]), 'non_autorizzato', 'l’autista non cambia i codici Pushover');
ok((await one('authenticated', DEV_R3, `select public.shuttle_set_duty(2) j`)).j.slot === 2, 'autista 2 di turno oggi');
const pd = await pins3();
ok(pd.filter((p) => p.duty).map((p) => `${p.role}${p.slot}`).join() === 'autista2', 'elenco: un solo autista di turno');
await db.query(`update public.shuttle_settings set duty_date = current_date - 1 where id = 1`);
ok((await pins3()).every((p) => !p.duty), 'il turno vale solo per il giorno scelto');
await one('authenticated', DEV_R3, `select public.shuttle_set_duty(null) j`);
ok((await db.query(`select duty_slot, duty_date from public.shuttle_settings where id = 1`)).rows[0].duty_slot === null, 'nessuno di turno');
await expectError(as('authenticated', DEV_R3, `select public.shuttle_set_duty(9)`), 'non_valida:Autista non trovato', 'turno a un autista che non c’è: rifiutato');
await expectError(as('authenticated', DEV_D, `select public.shuttle_set_duty(1)`), 'non_autorizzato', 'l’autista non sceglie il turno');
ok((await one('authenticated', DEV_R3, `select public.shuttle_pin_set_push('autista', 1, '') j`)).j.push === false, 'codice Pushover tolto');
// Programma settimanale
const dow = Number((await db.query(`select extract(isodow from (now() at time zone 'Europe/Rome'))::int d`)).rows[0].d);
ok(JSON.stringify((await one('authenticated', DEV_R3, `select public.shuttle_pin_set_days('autista', 1, array[7,1,1,2]) j`)).j.workDays) === '[1,2,7]', 'giorni salvati in ordine, senza doppioni');
await one('authenticated', DEV_R3, `select public.shuttle_pin_set_days('autista', 2, array[$1::int]) j`, [dow]);
const pw = await pins3();
ok(pw.find((p) => p.role === 'autista' && p.slot === 2).workingToday === true, 'chi ha oggi spuntato guida oggi');
await expectError(as('authenticated', DEV_R3, `select public.shuttle_pin_set_days('autista', 1, array[8])`), 'non_valida:Giorni non validi', 'giorno 8 rifiutato');
await expectError(as('authenticated', DEV_R3, `select public.shuttle_pin_set_days('reception', 2, array[1])`), 'non_valida:Il programma dei giorni vale solo per gli autisti', 'niente programma per la reception');
await expectError(as('authenticated', DEV_D, `select public.shuttle_pin_set_days('autista', 1, array[1])`), 'non_autorizzato', 'l’autista non cambia il programma');
await expectError(as('authenticated', DEV_D, `select public.shuttle_pins_list()`), 'non_autorizzato', 'l’autista non vede i PIN');
await expectError(as('anon', null, `select public.shuttle_pins_list()`), 'permission denied', 'anonimi: niente elenco PIN');
// ripristino per i controlli successivi: reception con il PIN iniziale sul dispositivo DEV_R
await db.query(`select public.shuttle_admin_set_pin('reception', $1, 1)`, [PIN_R]);
await as('authenticated', DEV_R, `select public.shuttle_staff_login($1)`, [PIN_R]);

// --- Tentativi a ripetizione da più dispositivi: blocco globale e sblocco della reception
await db.query(`delete from public.shuttle_pin_failures`);
const attackers = Array.from({ length: 5 }, (_, i) => `22222222-0000-4000-8000-00000000000${i}`);
await db.exec(`insert into auth.users (id) values ${attackers.map((a) => `('${a}')`).join(',')};`);
for (const a of attackers) for (let i = 0; i < 4; i++) await as('authenticated', a, `select public.shuttle_staff_login('000000')`);
const blocked = (await one('authenticated', DEV_R2, `select public.shuttle_staff_login($1) j`, [PIN_R])).j;
ok(blocked.error === 'accesso_bloccato', `20 PIN errati in un’ora da dispositivi diversi: nuovi accessi sospesi anche con il PIN giusto (${JSON.stringify(blocked)})`);
ok((await one('authenticated', DEV_R, `select count(*)::int c from public.shuttle_rides`)).c > 0, 'i dispositivi già collegati restano dentro');
const info = (await one('authenticated', DEV_R, `select public.shuttle_pin_failures_info() j`)).j;
ok(info.blocked === true && info.lastHour === 20 && info.lastDay === 20, `la reception vede i tentativi errati: ${JSON.stringify(info)}`);
await expectError(as('authenticated', DEV_D, `select public.shuttle_clear_pin_failures()`), 'non_autorizzato', 'l’autista non sblocca gli accessi');
ok((await one('authenticated', DEV_R, `select public.shuttle_clear_pin_failures() n`)).n === 20, 'la reception azzera i tentativi');
ok((await one('authenticated', DEV_R2, `select public.shuttle_staff_login($1) j`, [PIN_R])).j.role === 'reception', 'dopo lo sblocco si entra di nuovo');
await expectError(as('anon', null, `select public.shuttle_pin_failures_info()`), 'permission denied', 'tentativi errati non visibili agli anonimi');

// --- Area ospite: limiti contro le prenotazioni a raffica
await db.query(`update public.shuttle_settings set pickup_gap_minutes = 0`);
const g122 = (await one('anon', null, `select public.shuttle_guest_login('122') j`)).j;
const g122Ride = (time) => as('anon', null, `select public.shuttle_guest_create_ride($1::uuid, $2::date, $3::time, 'andata', 'seceda', 1, null, true) j`, [g122.token, tomorrow, time]);
for (const time of ['08:00', '08:30', '09:00', '09:30']) await g122Ride(time);
await expectError(g122Ride('10:00'), 'non_valida:troppe_corse', 'quinta corsa aperta della stessa camera nello stesso giorno: rifiutata');
const r122 = (await as('anon', null, `select public.shuttle_guest_rides($1::uuid) j`, [g122.token])).rows[0].j;
await as('anon', null, `select public.shuttle_guest_cancel_ride($1::uuid, $2::uuid)`, [g122.token, r122[0].id]);
ok((await g122Ride('10:00')).rows[0].j.status === 'richiesta', 'cancellata una corsa, se ne può prenotare un’altra');
ok((await one('authenticated', DEV_R, `select * from public.shuttle_reception_create_ride('122', null, null, $1::date, '10:30', 'andata', 'seceda', 1, null)`, [tomorrow])).status === 'richiesta', 'la reception può aggiungere corse oltre il limite');
await db.query(`update public.shuttle_settings set pickup_gap_minutes = 20`);
for (let i = 0; i < 8; i++) await one('anon', null, `select public.shuttle_guest_login('122') j`);
ok((await one('anon', null, `select public.shuttle_guest_login('122') j`)).j.error === 'troppi_tentativi', 'oltre 10 accessi in 10 minuti per la stessa camera: si chiede di riprovare');

// --- Pubblicazione realtime e funzioni esposte
const pub = (await db.query(`select tablename from pg_publication_tables where pubname='supabase_realtime' order by 1`)).rows.map((x) => x.tablename).join(',');
ok(pub === 'shuttle_rides,shuttle_stays', `tabelle in realtime: ${pub}`);
const exposed = (await db.query(`select p.proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 'shuttle%' and has_function_privilege('anon', p.oid, 'execute') order by 1`)).rows.map((x) => x.proname).join(',');
ok(exposed === 'shuttle_guest_busy,shuttle_guest_cancel_ride,shuttle_guest_create_ride,shuttle_guest_login,shuttle_guest_rides,shuttle_guest_settings', `funzioni eseguibili da anonimo: ${exposed}`);
const adminExposed = (await db.query(`select has_function_privilege('authenticated', 'public.shuttle_admin_set_pin(text,text,integer)', 'execute') x`)).rows[0].x;
ok(adminExposed === false, 'shuttle_admin_set_pin non eseguibile dall’app');

// --- Lo schema si può rieseguire su un database in uso (aggiornamenti): impostazioni e corse restano
const before = (await db.query(`select destinations::text d, pickup_gap_minutes g, (select count(*)::int from public.shuttle_rides) n from public.shuttle_settings`)).rows[0];
await db.exec(readFileSync(schemaPath, 'utf8'));
const after = (await db.query(`select destinations::text d, pickup_gap_minutes g, (select count(*)::int from public.shuttle_rides) n from public.shuttle_settings`)).rows[0];
ok(before.d === after.d && before.g === after.g && before.n === after.n, 'schema rieseguibile senza perdere impostazioni e corse');

console.log(failures ? `\n${failures} FALLITI` : '\nTutti i controlli SQL superati');
process.exit(failures ? 1 : 0);
