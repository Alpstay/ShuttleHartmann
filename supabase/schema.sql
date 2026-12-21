-- =============================================================================
-- Shuttle Chalet Hotel Hartmann · schema Supabase / PostgreSQL
--
-- Principi
--  * Slope (via La Scatola) è la fonte di verità per le presenze: qui si copiano solo
--    room_name e reservation_id, senza mai modificarli.
--  * Le tabelle sono in sola lettura per lo staff (RLS). Ogni scrittura passa da funzioni
--    SECURITY DEFINER che applicano le stesse regole di src/domain/rules.ts.
--  * Accessi con PIN: reception e autista entrano con un PIN di 4 cifre (salvato solo come hash)
--    su una sessione anonima di Supabase Auth; il PIN decide il ruolo.
--  * L'ospite non ha accesso alle tabelle: si riconosce con il numero di camera (solo camere con un
--    soggiorno attivo) e riceve un token di sessione.
--
-- Esecuzione: incollare tutto nell'SQL Editor del progetto Supabase ed eseguire.
-- Lo script è rieseguibile (create or replace / if not exists).
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Tabelle
-- ---------------------------------------------------------------------------

create table if not exists public.shuttle_settings (
  id               smallint primary key default 1 check (id = 1),
  rooms            jsonb not null default '["101","102","103","105","107","108","119","121","122"]'::jsonb,
  guest_access     text not null default 'camere_occupate' check (guest_access in ('camere_occupate', 'tutte_le_camere')),
  destinations     jsonb not null,
  seats            int  not null default 8  check (seats between 1 and 8),
  wait_minutes     int  not null default 5  check (wait_minutes between 1 and 30),
  service_start    time not null default '08:00',
  service_end      time not null default '17:30',
  min_lead_minutes int  not null default 15 check (min_lead_minutes between 0 and 240),
  reception_phone  text not null default '+39 0471 774440',
  updated_at       timestamptz not null default now(),
  check (service_start < service_end),
  check (jsonb_typeof(destinations) = 'array'),
  check (jsonb_typeof(rooms) = 'array')
);

-- Aggiunte successive (lo script resta rieseguibile su un database già in uso).
-- 07/12/2026: autista di turno (scelto dalla reception, vale solo per duty_date): riceve lui gli avvisi Pushover.
alter table public.shuttle_settings
  add column if not exists duty_slot int,
  add column if not exists duty_date date;
alter table public.shuttle_settings
  add column if not exists pickup_gap_minutes int not null default 20 check (pickup_gap_minutes between 0 and 120),
  -- Pausa di metà giornata (servizio 08:00–11:30 e 14:00–17:30): vuote = nessuna pausa.
  add column if not exists pause_start time default '11:30',
  add column if not exists pause_end   time default '14:00',
  -- Taxi proposto all'ospite fuori orario.
  add column if not exists taxi_name  text not null default 'Taxi Fleur',
  add column if not exists taxi_phone text not null default '+39 335 63 45 264';
-- Posti sul mezzo: al massimo 8 (dal 03/12/2026; prima fino a 60).
update public.shuttle_settings set seats = 8 where seats > 8;
alter table public.shuttle_settings drop constraint if exists shuttle_settings_seats_check;
alter table public.shuttle_settings add constraint shuttle_settings_seats_check check (seats between 1 and 8);

insert into public.shuttle_settings (id, destinations)
values (1, '[
  {"id":"seceda","name":"Seceda","place":"Ortisei","active":true,
   "meetingPoint":"Stazione a valle della funivia Ortisei–Seceda","mapLink":"Funivia Ortisei Seceda, Ortisei"},
  {"id":"alpe-di-siusi","name":"Alpe di Siusi","place":"Ortisei","active":true,
   "meetingPoint":"Stazione a valle della cabinovia Ortisei–Alpe di Siusi","mapLink":"Cabinovia Ortisei Alpe di Siusi, Ortisei"},
  {"id":"palmer","name":"Palmer (Campetti scuola)","place":"Ortisei","active":true,"meetingPoint":"","mapLink":""},
  {"id":"col-raiser","name":"Col Raiser (Gardena Ronda/Saslong)","place":"S. Cristina","active":true,
   "meetingPoint":"Stazione a valle della Gardena Ronda (Saslong)","mapLink":"Gardena Ronda Express Saslong, Santa Cristina Valgardena"},
  {"id":"monte-pana","name":"Monte Pana","place":"S. Cristina","active":true,"meetingPoint":"","mapLink":""}
]'::jsonb)
on conflict (id) do nothing;

-- PIN dello staff, salvati solo come hash con sale. Ogni ruolo può avere più PIN (uno per persona:
-- slot 1, 2, 3… con un nome facoltativo, es. «Anna» o «Autista Mario»), gestiti dalla reception.
-- Tutti di 4 cifre e tutti diversi tra loro: il PIN dice chi entra.
create table if not exists public.shuttle_access (
  role       text not null check (role in ('reception', 'autista')),
  slot       smallint not null default 1,
  pin_salt   text not null,
  pin_hash   text not null,
  updated_at timestamptz not null default now(),
  primary key (role, slot)
);
alter table public.shuttle_access add column if not exists pin_digits smallint;
-- Database creato prima del 23/11/2026: un solo PIN per ruolo. Si aggiunge lo slot (il PIN autista
-- esistente diventa «Autista 1») e la chiave passa da (role) a (role, slot).
alter table public.shuttle_access add column if not exists slot smallint not null default 1;
do $$
begin
  if exists (select 1 from pg_constraint c
              where c.conrelid = 'public.shuttle_access'::regclass and c.contype = 'p'
                and array_length(c.conkey, 1) = 1) then
    alter table public.shuttle_access drop constraint shuttle_access_pkey;
    alter table public.shuttle_access add primary key (role, slot);
  end if;
end
$$;
alter table public.shuttle_access add column if not exists label text;
alter table public.shuttle_access drop constraint if exists shuttle_access_slot_check;
alter table public.shuttle_access add constraint shuttle_access_slot_check check (slot between 1 and 20);
-- 07/12/2026: codice utente Pushover della persona (avvisi sul telefono anche bloccato, supabase/pushover.sql).
alter table public.shuttle_access add column if not exists pushover_user text;
alter table public.shuttle_access drop constraint if exists shuttle_access_pushover_check;
alter table public.shuttle_access add constraint shuttle_access_pushover_check check (pushover_user ~ '^[A-Za-z0-9]{30}$');
-- 07/12/2026: giorni in cui l'autista guida (1 = lunedì … 7 = domenica, come isodow). Null = nessun programma.
alter table public.shuttle_access add column if not exists work_days smallint[];
alter table public.shuttle_access drop constraint if exists shuttle_access_work_days_check;
alter table public.shuttle_access add constraint shuttle_access_work_days_check check (work_days <@ array[1,2,3,4,5,6,7]::smallint[]);

-- Dispositivi collegati: utente (anonimo) di Supabase Auth che ha inserito un PIN valido.
-- slot = con quale PIN del ruolo è entrato (Reception 1, Autista 2…).
create table if not exists public.shuttle_staff (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  role       text not null check (role in ('reception', 'autista')),
  slot       smallint not null default 1,
  created_at timestamptz not null default now()
);
alter table public.shuttle_staff add column if not exists slot smallint not null default 1;

create table if not exists public.shuttle_pin_failures (
  id      bigint generated always as identity primary key,
  user_id uuid,
  at      timestamptz not null default now()
);
create index if not exists shuttle_pin_failures_at on public.shuttle_pin_failures (at);

-- Camera abilitata allo shuttle per la durata del soggiorno (l'ospite entra con il numero di camera).
create table if not exists public.shuttle_stays (
  id             uuid primary key default gen_random_uuid(),
  room           text not null check (char_length(room) between 1 and 20),
  reservation_id text,                         -- reservation_id di Slope, invariato
  source         text not null default 'presenze' check (source in ('presenze', 'manuale')),
  synced_at      timestamptz,                  -- ultimo allineamento con le presenze di La Scatola
  persons        int check (persons between 1 and 60),
  valid_from     date not null,
  valid_until    date not null,
  created_at     timestamptz not null default now(),
  created_by     uuid references auth.users (id),
  revoked_at     timestamptz,
  check (valid_from <= valid_until)
);
create unique index if not exists shuttle_stays_one_active_per_room
  on public.shuttle_stays (room) where revoked_at is null;

create table if not exists public.shuttle_rides (
  id                     uuid primary key default gen_random_uuid(),
  stay_id                uuid references public.shuttle_stays (id),
  room                   text not null,
  reservation_id         text,                 -- reservation_id di Slope, invariato
  service_date           date not null,
  ride_time              time not null,
  direction              text not null check (direction in ('andata', 'ritorno')),
  destination_id         text not null,
  destination_name       text not null,
  persons                int  not null check (persons between 1 and 60),
  note                   text check (char_length(note) <= 200),
  created_by             text not null check (created_by in ('ospite', 'reception')),
  status                 text not null default 'richiesta'
                         check (status in ('richiesta', 'confermata', 'sul_posto', 'completata', 'no_show', 'annullata')),
  read_at                timestamptz,
  last_message           text check (last_message in ('arrivato', 'sette_minuti', 'traffico')),
  last_message_at        timestamptz,
  arrived_at             timestamptz,
  completed_at           timestamptz,
  no_show_at             timestamptz,
  cancelled_at           timestamptz,
  cancelled_by           text check (cancelled_by in ('ospite', 'reception', 'autista', 'sistema')),
  charge_decision        text check (charge_decision in ('da_valutare', 'addebitare', 'non_addebitare')),
  conditions_accepted_at timestamptz,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now()
);
create index if not exists shuttle_rides_day on public.shuttle_rides (service_date, ride_time);
create index if not exists shuttle_rides_stay on public.shuttle_rides (stay_id);

-- Registro immutabile: chi ha fatto cosa e quando (utile per contestazioni sugli addebiti).
create table if not exists public.shuttle_ride_events (
  id              bigint generated always as identity primary key,
  ride_id         uuid not null references public.shuttle_rides (id) on delete cascade,
  kind            text not null check (kind in ('creata', 'messaggio', 'letta', 'completata', 'no_show', 'annullata', 'addebito')),
  actor           text not null check (actor in ('ospite', 'reception', 'autista', 'sistema')),
  actor_user      uuid,
  message         text,
  charge_decision text,
  at              timestamptz not null default now()
);
create index if not exists shuttle_ride_events_ride on public.shuttle_ride_events (ride_id, at);
-- 07/12/2026: «letta» = l'autista ha aperto il viaggio (conferma di lettura per l'ospite).
alter table public.shuttle_ride_events drop constraint if exists shuttle_ride_events_kind_check;
alter table public.shuttle_ride_events add constraint shuttle_ride_events_kind_check
  check (kind in ('creata', 'messaggio', 'letta', 'completata', 'no_show', 'annullata', 'addebito'));

create table if not exists public.shuttle_guest_sessions (
  token        uuid primary key default gen_random_uuid(),
  stay_id      uuid not null references public.shuttle_stays (id) on delete cascade,
  created_at   timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);

create table if not exists public.shuttle_login_failures (
  id   bigint generated always as identity primary key,
  room text not null,
  at   timestamptz not null default now()
);
create index if not exists shuttle_login_failures_room on public.shuttle_login_failures (room, at);

-- ---------------------------------------------------------------------------
-- Sicurezza: RLS in sola lettura per lo staff, nessun accesso diretto per gli anonimi
-- ---------------------------------------------------------------------------

alter table public.shuttle_settings       enable row level security;
alter table public.shuttle_access         enable row level security;
alter table public.shuttle_pin_failures   enable row level security;
alter table public.shuttle_staff          enable row level security;
alter table public.shuttle_stays          enable row level security;
alter table public.shuttle_rides          enable row level security;
alter table public.shuttle_ride_events    enable row level security;
alter table public.shuttle_guest_sessions enable row level security;
alter table public.shuttle_login_failures enable row level security;

revoke insert, update, delete, truncate on
  public.shuttle_settings, public.shuttle_staff, public.shuttle_stays, public.shuttle_rides,
  public.shuttle_ride_events, public.shuttle_guest_sessions, public.shuttle_login_failures,
  public.shuttle_access, public.shuttle_pin_failures
from anon, authenticated;
revoke select on public.shuttle_guest_sessions, public.shuttle_login_failures,
  public.shuttle_access, public.shuttle_pin_failures from anon, authenticated;

create or replace function public.shuttle_role()
returns text
language sql stable security definer
set search_path = public, pg_temp
as $$
  select role from public.shuttle_staff where user_id = auth.uid()
$$;

drop policy if exists shuttle_staff_self on public.shuttle_staff;
create policy shuttle_staff_self on public.shuttle_staff
  for select to authenticated using (user_id = auth.uid());

drop policy if exists shuttle_settings_staff on public.shuttle_settings;
create policy shuttle_settings_staff on public.shuttle_settings
  for select to authenticated using (public.shuttle_role() is not null);

drop policy if exists shuttle_stays_staff on public.shuttle_stays;
create policy shuttle_stays_staff on public.shuttle_stays
  for select to authenticated using (public.shuttle_role() is not null);

drop policy if exists shuttle_rides_staff on public.shuttle_rides;
create policy shuttle_rides_staff on public.shuttle_rides
  for select to authenticated using (public.shuttle_role() is not null);

drop policy if exists shuttle_ride_events_staff on public.shuttle_ride_events;
create policy shuttle_ride_events_staff on public.shuttle_ride_events
  for select to authenticated using (public.shuttle_role() is not null);

-- ---------------------------------------------------------------------------
-- Funzioni di supporto
-- ---------------------------------------------------------------------------

drop function if exists public.shuttle_issue_pin(text, text, int, date);
drop function if exists public.shuttle_new_pin(text);
drop function if exists public.shuttle_guest_login(text, text);

create or replace function public.shuttle_today()
returns date
language sql stable
set search_path = public, pg_temp
as $$
  select (now() at time zone 'Europe/Rome')::date
$$;

create or replace function public.shuttle_require_staff(p_roles text[] default array['reception', 'autista'])
returns text
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  r text := public.shuttle_role();
begin
  if r is null or not (r = any (p_roles)) then
    raise exception 'non_autorizzato' using errcode = 'P0001';
  end if;
  return r;
end
$$;

-- Stesse regole di validateRideInput() in src/domain/rules.ts.
create or replace function public.shuttle_ride_problems(
  p_date date, p_time time, p_destination text, p_persons int,
  p_conditions boolean, p_actor text, p_valid_from date, p_valid_until date
)
returns text[]
language plpgsql stable
set search_path = public, pg_temp
as $$
declare
  s       public.shuttle_settings;
  today   date := public.shuttle_today();
  now_t   time := (now() at time zone 'Europe/Rome')::time;
  probs   text[] := array[]::text[];
  lead    int;
  dest    jsonb;
begin
  select * into s from public.shuttle_settings where id = 1;

  if p_date is null or p_date < today then
    probs := array_append(probs, 'data_non_valida');
  elsif p_actor = 'ospite' and p_date > today + 1 then
    probs := array_append(probs, 'data_troppo_lontana');
  end if;

  if p_date is not null and p_valid_until is not null
     and (p_date > p_valid_until or p_date < p_valid_from) then
    probs := array_append(probs, 'data_fuori_soggiorno');
  end if;

  if p_time is null then
    probs := array_append(probs, 'orario_non_valido');
  else
    if p_time < s.service_start or p_time > s.service_end
       or (s.pause_start is not null and s.pause_end is not null and s.pause_start < s.pause_end
           and p_time > s.pause_start and p_time < s.pause_end) then
      probs := array_append(probs, 'fuori_orario_servizio');
    end if;
    if p_date = today then
      lead := case when p_actor = 'ospite' then s.min_lead_minutes else 0 end;
      if (extract(hour from p_time) * 60 + extract(minute from p_time))
         < (extract(hour from now_t) * 60 + extract(minute from now_t) + lead) then
        probs := array_append(probs, 'troppo_presto');
      end if;
    end if;
  end if;

  if p_persons is null or p_persons < 1 or p_persons > s.seats then
    probs := array_append(probs, 'persone_non_valide');
  end if;

  select d into dest from jsonb_array_elements(s.destinations) d where d ->> 'id' = p_destination limit 1;
  if dest is null or not coalesce((dest ->> 'active')::boolean, false) then
    probs := array_append(probs, 'destinazione_non_valida');
  end if;

  if p_actor = 'ospite' and not coalesce(p_conditions, false) then
    probs := array_append(probs, 'condizioni_non_accettate');
  end if;

  return probs;
end
$$;

-- Il mezzo è uno solo (stesse regole di checkTrip() in src/domain/rules.ts): un viaggio = stessa data,
-- stesso orario, stesso punto di ritiro (hotel all'andata, impianto al ritorno) e, all'andata, stessa
-- destinazione (dal 07/12/2026: due partenze dall'hotel alla stessa ora verso impianti diversi sono due
-- viaggi); accoglie più camere fino ai posti (mai più di 8); due viaggi diversi devono stare ad almeno
-- pickup_gap_minutes di distanza (per l'ospite è un blocco, la reception può confermare comunque).
-- Ritorno già prenotato (impianto → hotel): solo la reception aggiunge altre persone allo stesso viaggio
-- (decisione del 03/12/2026); per l'ospite quell'orario è occupato.
drop function if exists public.shuttle_trip_problem(date, time, text, text, int);
create or replace function public.shuttle_trip_problem(
  p_date date, p_time time, p_direction text, p_destination text, p_persons int, p_actor text
)
returns text
language plpgsql stable
set search_path = public, pg_temp
as $$
declare
  s    public.shuttle_settings;
  pick text := case when p_direction = 'andata' then 'hotel>' || p_destination else p_destination end;
  same int;
begin
  select * into s from public.shuttle_settings where id = 1;
  select coalesce(sum(r.persons), 0) into same
    from public.shuttle_rides r
   where r.service_date = p_date and r.ride_time = p_time
     and r.status in ('richiesta', 'confermata', 'sul_posto')
     and (case when r.direction = 'andata' then 'hotel>' || r.destination_id else r.destination_id end) = pick;
  if same > 0 and p_actor = 'ospite' and p_direction = 'ritorno' then
    return 'orario_occupato';
  end if;
  if same > 0 and same + p_persons > least(s.seats, 8) then
    return 'posti_esauriti';
  end if;
  if s.pickup_gap_minutes > 0 and exists (
    select 1 from public.shuttle_rides r
     where r.service_date = p_date
       and r.status in ('richiesta', 'confermata', 'sul_posto')
       and not (r.ride_time = p_time and (case when r.direction = 'andata' then 'hotel>' || r.destination_id else r.destination_id end) = pick)
       and abs(extract(epoch from (r.ride_time - p_time))) / 60 < s.pickup_gap_minutes
  ) then
    return 'orario_occupato';
  end if;
  return null;
end
$$;

-- Hash del PIN dello staff (SHA-256 con sale casuale). La tabella non è leggibile dall'app. I PIN hanno
-- 4 cifre (scelta della reception, 23/11/2026): contro i tentativi a ripetizione valgono i limiti di
-- shuttle_staff_login (blocco per dispositivo e blocco generale con sblocco dalla reception).
create or replace function public.shuttle_pin_hash(p_salt text, p_pin text)
returns text
language sql immutable
as $$
  select encode(sha256(convert_to(p_salt || ':' || p_pin, 'UTF8')), 'hex')
$$;

-- Le versioni con un solo PIN per ruolo avevano firme senza slot: si tolgono, altrimenti le chiamate
-- con due argomenti sarebbero ambigue.
drop function if exists public.shuttle_store_pin(text, text);
drop function if exists public.shuttle_admin_set_pin(text, text);
drop function if exists public.shuttle_set_pin(text, text);
drop function if exists public.shuttle_disconnect(text);

create or replace function public.shuttle_store_pin(p_role text, p_pin text, p_slot int default 1)
returns void
language plpgsql volatile
set search_path = public, pg_temp
as $$
declare
  salt text := replace(gen_random_uuid()::text, '-', '');
begin
  if p_role not in ('reception', 'autista') or coalesce(p_pin, '') !~ '^\d{4}$' then
    raise exception 'non_valida:Il PIN deve avere 4 cifre.' using errcode = 'P0001';
  end if;
  if coalesce(p_slot, 0) not between 1 and 20 then
    raise exception 'non_valida:Al massimo 20 PIN per ruolo.' using errcode = 'P0001';
  end if;
  -- Il PIN decide chi entra: deve essere diverso da tutti gli altri PIN (reception e autisti).
  if exists (select 1 from public.shuttle_access a
              where not (a.role = p_role and a.slot = p_slot)
                and a.pin_hash = public.shuttle_pin_hash(a.pin_salt, p_pin)) then
    raise exception 'non_valida:Ogni PIN deve essere diverso: questo è già usato da un altro.' using errcode = 'P0001';
  end if;
  insert into public.shuttle_access (role, slot, pin_salt, pin_hash, pin_digits, updated_at)
  values (p_role, p_slot, salt, public.shuttle_pin_hash(salt, p_pin), 4, now())
  on conflict (role, slot) do update set pin_salt = excluded.pin_salt, pin_hash = excluded.pin_hash,
                                         pin_digits = excluded.pin_digits, updated_at = now();
end
$$;

create or replace function public.shuttle_actor(p_role text)
returns text
language sql immutable
as $$
  select case when p_role = 'autista' then 'autista' else 'reception' end
$$;

create or replace function public.shuttle_destination_name(p_destination text)
returns text
language sql stable
set search_path = public, pg_temp
as $$
  select coalesce(
    (select d ->> 'name' from public.shuttle_settings s, jsonb_array_elements(s.destinations) d
      where s.id = 1 and d ->> 'id' = p_destination limit 1),
    p_destination)
$$;

-- ---------------------------------------------------------------------------
-- Reception
-- ---------------------------------------------------------------------------

create or replace function public.shuttle_save_settings(p jsonb)
returns public.shuttle_settings
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  s public.shuttle_settings;
begin
  perform public.shuttle_require_staff(array['reception']);
  if p ? 'rooms' and (jsonb_typeof(p -> 'rooms') <> 'array' or jsonb_array_length(p -> 'rooms') = 0) then
    raise exception 'non_valida:Indica almeno una camera.' using errcode = 'P0001';
  end if;
  if p ? 'seats' and coalesce((p ->> 'seats')::int, 0) not between 1 and 8 then
    raise exception 'non_valida:I posti sul mezzo vanno da 1 a 8.' using errcode = 'P0001';
  end if;
  update public.shuttle_settings set
    rooms            = coalesce((select jsonb_agg(distinct trim(r)) from jsonb_array_elements_text(p -> 'rooms') r
                                  where trim(r) <> ''), rooms),
    guest_access     = coalesce(p ->> 'guestAccess', guest_access),
    destinations     = coalesce(p -> 'destinations', destinations),
    seats            = coalesce((p ->> 'seats')::int, seats),
    wait_minutes     = coalesce((p ->> 'waitMinutes')::int, wait_minutes),
    service_start    = coalesce((p ->> 'serviceStart')::time, service_start),
    service_end      = coalesce((p ->> 'serviceEnd')::time, service_end),
    min_lead_minutes = coalesce((p ->> 'minLeadMinutes')::int, min_lead_minutes),
    reception_phone  = coalesce(p ->> 'receptionPhone', reception_phone),
    pickup_gap_minutes = coalesce((p ->> 'pickupGapMinutes')::int, pickup_gap_minutes),
    pause_start      = case when p ? 'pauseStart' then nullif(p ->> 'pauseStart', '')::time else pause_start end,
    pause_end        = case when p ? 'pauseEnd' then nullif(p ->> 'pauseEnd', '')::time else pause_end end,
    taxi_name        = coalesce(p ->> 'taxiName', taxi_name),
    taxi_phone       = coalesce(p ->> 'taxiPhone', taxi_phone),
    updated_at       = now()
  where id = 1
  returning * into s;
  return s;
end
$$;

-- PIN dello staff: da cambiare solo dalla reception (i PIN si impostano anche dall'SQL Editor con
-- shuttle_admin_set_pin, che non è esposta all'app). p_slot: per gli autisti 1, 2 o 3.
-- Impostare un PIN scollega i dispositivi entrati con il PIN precedente (di quel ruolo e slot).
create or replace function public.shuttle_admin_set_pin(p_role text, p_pin text, p_slot int default 1)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_store_pin(p_role, p_pin, p_slot);
  delete from public.shuttle_staff where role = p_role and slot = p_slot;
end
$$;

create or replace function public.shuttle_set_pin(p_role text, p_pin text, p_slot int default 1)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_require_staff(array['reception']);
  perform public.shuttle_store_pin(p_role, p_pin, p_slot);
  delete from public.shuttle_staff where role = p_role and slot = p_slot and user_id <> auth.uid();
end
$$;

-- Gestione dei PIN dalla reception (pagina «PIN dello staff»): elenco, aggiunta, modifica, cancellazione.
drop function if exists public.shuttle_remove_pin(int);

-- Elenco dei PIN, senza hash: ruolo, numero, nome, dispositivi collegati, se è il PIN di chi guarda.
create or replace function public.shuttle_pins_list()
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_require_staff(array['reception']);
  return coalesce((
    select json_agg(json_build_object(
             'role', a.role, 'slot', a.slot, 'label', a.label, 'updatedAt', a.updated_at,
             'devices', (select count(*)::int from public.shuttle_staff s where s.role = a.role and s.slot = a.slot),
             'mine', exists (select 1 from public.shuttle_staff s
                              where s.user_id = auth.uid() and s.role = a.role and s.slot = a.slot),
             -- Pushover: solo se c'è il codice (mai il codice stesso) e chi è di turno oggi.
             'push', a.pushover_user is not null,
             'workDays', coalesce(to_json(a.work_days), '[]'::json),
             'workingToday', a.role = 'autista' and extract(isodow from (now() at time zone 'Europe/Rome'))::smallint = any (coalesce(a.work_days, '{}')),
             'duty', a.role = 'autista' and exists (select 1 from public.shuttle_settings st
                       where st.duty_slot = a.slot and st.duty_date = (now() at time zone 'Europe/Rome')::date))
           order by a.role desc, a.slot)
      from public.shuttle_access a
  ), '[]'::json);
end
$$;

-- Codice utente Pushover di una persona (solo reception). Vuoto = toglie. Il codice non torna mai indietro.
create or replace function public.shuttle_pin_set_push(p_role text, p_slot int, p_key text)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  k text := nullif(regexp_replace(coalesce(p_key, ''), '\s', '', 'g'), '');
begin
  perform public.shuttle_require_staff(array['reception']);
  if k is not null and k !~ '^[A-Za-z0-9]{30}$' then
    raise exception 'non_valida:Il codice Pushover ha 30 lettere e numeri: copialo dall''app Pushover dell''autista.' using errcode = 'P0001';
  end if;
  update public.shuttle_access set pushover_user = k, updated_at = now() where role = p_role and slot = p_slot;
  if not found then
    raise exception 'non_valida:PIN non trovato.' using errcode = 'P0001';
  end if;
  return json_build_object('role', p_role, 'slot', p_slot, 'push', k is not null);
end
$$;

-- Programma settimanale di un autista (solo reception): giorni 1 = lunedì … 7 = domenica.
create or replace function public.shuttle_pin_set_days(p_role text, p_slot int, p_days int[])
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  d smallint[] := (select coalesce(array_agg(distinct x order by x), '{}') from unnest(coalesce(p_days, '{}')) x);
begin
  perform public.shuttle_require_staff(array['reception']);
  if p_role <> 'autista' then
    raise exception 'non_valida:Il programma dei giorni vale solo per gli autisti.' using errcode = 'P0001';
  end if;
  if not d <@ array[1,2,3,4,5,6,7]::smallint[] then
    raise exception 'non_valida:Giorni non validi.' using errcode = 'P0001';
  end if;
  update public.shuttle_access set work_days = d, updated_at = now() where role = p_role and slot = p_slot;
  if not found then
    raise exception 'non_valida:PIN non trovato.' using errcode = 'P0001';
  end if;
  return json_build_object('role', p_role, 'slot', p_slot, 'workDays', d);
end
$$;

-- Autista di turno oggi (solo reception): cambio del giorno, vince sul programma. p_slot null = segue il programma.
create or replace function public.shuttle_set_duty(p_slot int)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_require_staff(array['reception']);
  if p_slot is not null and not exists (select 1 from public.shuttle_access where role = 'autista' and slot = p_slot) then
    raise exception 'non_valida:Autista non trovato.' using errcode = 'P0001';
  end if;
  update public.shuttle_settings
     set duty_slot = p_slot,
         duty_date = case when p_slot is null then null else (now() at time zone 'Europe/Rome')::date end
   where id = 1;
  return json_build_object('slot', p_slot);
end
$$;

-- Aggiunge (p_slot null) o modifica un PIN. In modifica, p_pin vuoto cambia solo il nome; un PIN nuovo
-- scollega i dispositivi entrati con quello vecchio (non chi sta modificando). Restituisce {role, slot}.
create or replace function public.shuttle_pin_save(p_role text, p_slot int, p_pin text, p_label text)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  s int := p_slot;
  nome text := nullif(left(trim(coalesce(p_label, '')), 40), '');
begin
  perform public.shuttle_require_staff(array['reception']);
  if p_role not in ('reception', 'autista') then
    raise exception 'non_valida:Ruolo non valido.' using errcode = 'P0001';
  end if;
  if s is null then
    if coalesce(p_pin, '') = '' then
      raise exception 'non_valida:Il PIN deve avere 4 cifre.' using errcode = 'P0001';
    end if;
    perform pg_advisory_xact_lock(hashtext('shuttle_pin_' || p_role));
    select coalesce(min(g), 0) into s from generate_series(1, 20) g
     where not exists (select 1 from public.shuttle_access a where a.role = p_role and a.slot = g);
    if s = 0 then
      raise exception 'non_valida:Al massimo 20 PIN per ruolo.' using errcode = 'P0001';
    end if;
  elsif not exists (select 1 from public.shuttle_access a where a.role = p_role and a.slot = s) then
    raise exception 'non_valida:PIN non trovato.' using errcode = 'P0001';
  end if;
  if coalesce(p_pin, '') <> '' then
    perform public.shuttle_store_pin(p_role, p_pin, s);
    delete from public.shuttle_staff where role = p_role and slot = s and user_id <> auth.uid();
  end if;
  update public.shuttle_access set label = nome where role = p_role and slot = s;
  return json_build_object('role', p_role, 'slot', s);
end
$$;

-- Cancella un PIN e scollega i suoi dispositivi. Resta sempre almeno un PIN della reception, e non si
-- cancella il PIN con cui si è entrati (si resterebbe chiusi fuori).
create or replace function public.shuttle_pin_delete(p_role text, p_slot int)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_require_staff(array['reception']);
  if exists (select 1 from public.shuttle_staff s
              where s.user_id = auth.uid() and s.role = p_role and s.slot = p_slot) then
    raise exception 'non_valida:Non puoi cancellare il PIN con cui sei entrato.' using errcode = 'P0001';
  end if;
  if p_role = 'reception' and (select count(*) from public.shuttle_access where role = 'reception') <= 1 then
    raise exception 'non_valida:Serve almeno un PIN della reception.' using errcode = 'P0001';
  end if;
  delete from public.shuttle_access where role = p_role and slot = p_slot;
  delete from public.shuttle_staff where role = p_role and slot = p_slot;
end
$$;

-- Accesso con PIN su una sessione anonima di Supabase Auth: il PIN decide il ruolo e quale autista.
-- Restituisce {"role", "slot"} oppure {"error"} (niente eccezioni, così il tentativo fallito resta registrato).
-- Limiti contro chi prova i PIN a ripetizione (anche cambiando dispositivo): 5 errori in 10 minuti per
-- dispositivo, 20 in un'ora e 50 in 24 ore in tutto. Superati, nessun nuovo accesso finché i tentativi non
-- scadono o la reception non li azzera (shuttle_clear_pin_failures); i dispositivi già collegati restano dentro.
create or replace function public.shuttle_staff_login(p_pin text)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  uid   uuid := auth.uid();
  r     text;
  s     smallint;
  mine  int;
  hour  int;
  day   int;
begin
  if uid is null then
    return json_build_object('error', 'non_autorizzato');
  end if;
  delete from public.shuttle_pin_failures where at < now() - interval '1 day';
  select count(*) filter (where user_id = uid and at > now() - interval '10 minutes'),
         count(*) filter (where at > now() - interval '1 hour'),
         count(*)
    into mine, hour, day
    from public.shuttle_pin_failures;
  if mine >= 5 then
    return json_build_object('error', 'troppi_tentativi');
  end if;
  if hour >= 20 or day >= 50 then
    return json_build_object('error', 'accesso_bloccato');
  end if;
  select a.role, a.slot into r, s from public.shuttle_access a
   where a.pin_hash = public.shuttle_pin_hash(a.pin_salt, trim(coalesce(p_pin, ''))) limit 1;
  if r is null then
    insert into public.shuttle_pin_failures (user_id) values (uid);
    return json_build_object('error', 'pin_errato');
  end if;
  delete from public.shuttle_pin_failures where user_id = uid;
  insert into public.shuttle_staff (user_id, role, slot, created_at) values (uid, r, s, now())
  on conflict (user_id) do update set role = excluded.role, slot = excluded.slot, created_at = now();
  return json_build_object('role', r, 'slot', s,
                           'label', (select label from public.shuttle_access where role = r and slot = s));
end
$$;

-- Tentativi di PIN errati (solo reception): quanti nelle ultime 24 ore e se i nuovi accessi sono bloccati.
create or replace function public.shuttle_pin_failures_info()
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  hour int;
  day  int;
  last timestamptz;
begin
  perform public.shuttle_require_staff(array['reception']);
  select count(*) filter (where at > now() - interval '1 hour'), count(*), max(at)
    into hour, day, last
    from public.shuttle_pin_failures where at > now() - interval '1 day';
  return json_build_object('lastHour', hour, 'lastDay', day, 'lastAt', last, 'blocked', hour >= 20 or day >= 50);
end
$$;

-- Solo reception: azzera i tentativi errati e sblocca i nuovi accessi. Restituisce quanti ne ha tolti.
create or replace function public.shuttle_clear_pin_failures()
returns int
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  n int;
begin
  perform public.shuttle_require_staff(array['reception']);
  delete from public.shuttle_pin_failures;
  get diagnostics n = row_count;
  return n;
end
$$;

create or replace function public.shuttle_staff_logout()
returns void
language sql security definer
set search_path = public, pg_temp
as $$
  delete from public.shuttle_staff where user_id = auth.uid()
$$;

create or replace function public.shuttle_staff_devices()
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_require_staff(array['reception']);
  -- Un elemento per ruolo (totale dei dispositivi) con il dettaglio per ogni PIN del ruolo.
  -- pinDigits resta null: tutti i PIN hanno 4 cifre (campo delle versioni precedenti della pagina).
  return (
    select json_agg(json_build_object(
             'role', r.role, 'count', coalesce(c.n, 0), 'lastLoginAt', c.last, 'pinDigits', null,
             'slots', (select json_agg(json_build_object('slot', a.slot, 'label', a.label, 'pinSet', true,
                                                         'count', coalesce(cs.n, 0), 'lastLoginAt', cs.last)
                                       order by a.slot)
                         from public.shuttle_access a
                         left join (select slot, count(*)::int n, max(created_at) last from public.shuttle_staff
                                     where role = r.role group by slot) cs on cs.slot = a.slot
                        where a.role = r.role))
           order by r.role desc)
      from (values ('reception'), ('autista')) r(role)
      left join (select role, count(*)::int n, max(created_at) last from public.shuttle_staff group by role) c on c.role = r.role
  );
end
$$;

-- Solo reception: scollega i dispositivi di un ruolo (con p_slot, solo quelli di quell'autista).
create or replace function public.shuttle_disconnect(p_role text, p_slot int default null)
returns int
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  n int;
begin
  perform public.shuttle_require_staff(array['reception']);
  delete from public.shuttle_staff
   where role = p_role and (p_slot is null or slot = p_slot) and user_id <> auth.uid();
  get diagnostics n = row_count;
  return n;
end
$$;

-- Allinea le camere attive con le presenze di oggi (inviate dalla reception, che legge La Scatola).
-- p_items: [{"room","reservationId","persons","validUntil"}]. Stessa logica di syncRooms in demoStore.ts.
create or replace function public.shuttle_sync_rooms(p_items jsonb, p_complete boolean)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  it     jsonb;
  act    public.shuttle_stays;
  today  date := public.shuttle_today();
  rm     text;
  res    text;
  pers   int;
  until  date;
begin
  perform public.shuttle_require_staff(array['reception']);
  if jsonb_typeof(p_items) <> 'array' then
    raise exception 'non_valida' using errcode = 'P0001';
  end if;
  for it in select * from jsonb_array_elements(p_items) loop
    rm := trim(it ->> 'room');
    res := it ->> 'reservationId';
    pers := nullif(it ->> 'persons', '')::int;
    until := greatest((it ->> 'validUntil')::date, today);
    continue when coalesce(rm, '') = '' or coalesce(res, '') = '';
    select * into act from public.shuttle_stays where room = rm and revoked_at is null for update;
    if found and (act.reservation_id = res or act.reservation_id is null) then
      update public.shuttle_stays
         set reservation_id = res, source = 'presenze', persons = pers, valid_until = until, synced_at = now()
       where id = act.id;
    else
      if found then
        update public.shuttle_stays set revoked_at = now() where id = act.id;
      end if;
      insert into public.shuttle_stays (room, reservation_id, source, synced_at, persons, valid_from, valid_until, created_by)
      values (rm, res, 'presenze', now(), pers, today, until, auth.uid());
    end if;
  end loop;
  if p_complete then
    update public.shuttle_stays set revoked_at = now()
     where revoked_at is null and source = 'presenze' and reservation_id is not null
       and reservation_id not in (select x ->> 'reservationId' from jsonb_array_elements(p_items) x);
  end if;
end
$$;

-- Abilitazione manuale di una camera (presenza non disponibile).
create or replace function public.shuttle_enable_room(p_room text, p_persons int, p_valid_until date)
returns public.shuttle_stays
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  st    public.shuttle_stays;
  today date := public.shuttle_today();
  rm    text := trim(coalesce(p_room, ''));
begin
  perform public.shuttle_require_staff(array['reception']);
  if not exists (select 1 from public.shuttle_settings s, jsonb_array_elements_text(s.rooms) r where s.id = 1 and r = rm) then
    raise exception 'non_valida:Camera non presente nell''elenco.' using errcode = 'P0001';
  end if;
  select * into st from public.shuttle_stays
   where room = rm and revoked_at is null and today between valid_from and valid_until for update;
  if found then
    update public.shuttle_stays
       set persons = coalesce(p_persons, persons), valid_until = greatest(coalesce(p_valid_until, today), today)
     where id = st.id returning * into st;
    return st;
  end if;
  update public.shuttle_stays set revoked_at = now() where room = rm and revoked_at is null;
  insert into public.shuttle_stays (room, reservation_id, source, persons, valid_from, valid_until, created_by)
  values (rm, null, 'manuale', p_persons, today, greatest(coalesce(p_valid_until, today), today), auth.uid())
  returning * into st;
  return st;
end
$$;

create or replace function public.shuttle_revoke_stay(p_stay uuid)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_require_staff(array['reception']);
  update public.shuttle_stays set revoked_at = now() where id = p_stay and revoked_at is null;
end
$$;

-- Doppie prenotazioni (dal 21/12/2026): la stessa camera non può avere due corse aperte nello stesso giorno,
-- nella stessa direzione e verso lo stesso impianto a meno di DUPLICATE_RIDE_MINUTES (30) di distanza
-- (rules.ts). Impianti diversi restano possibili (la famiglia che si divide). Restituisce l'orario della
-- corsa già presente, oppure null.
drop function if exists public.shuttle_duplicate_ride(text, date, time, text);
create or replace function public.shuttle_duplicate_ride(p_room text, p_date date, p_time time, p_direction text, p_destination text)
returns time
language sql stable
set search_path = public, pg_temp
as $$
  select r.ride_time from public.shuttle_rides r
   where r.room = trim(p_room) and r.service_date = p_date and r.direction = p_direction
     and r.destination_id = p_destination and r.status in ('richiesta', 'confermata', 'sul_posto')
     and abs(extract(epoch from (r.ride_time - p_time))) < 30 * 60
   order by abs(extract(epoch from (r.ride_time - p_time)))
   limit 1
$$;

create or replace function public.shuttle_reception_create_ride(
  p_room text, p_stay_id uuid, p_reservation_id text,
  p_date date, p_time time, p_direction text, p_destination text, p_persons int, p_note text
)
returns public.shuttle_rides
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  probs text[];
  r     public.shuttle_rides;
  dup   time;
begin
  perform public.shuttle_require_staff(array['reception']);
  if coalesce(trim(p_room), '') = '' or p_direction not in ('andata', 'ritorno') then
    raise exception 'non_valida:camera' using errcode = 'P0001';
  end if;
  probs := public.shuttle_ride_problems(p_date, p_time, p_destination, p_persons, true, 'reception', null, null);
  if cardinality(probs) > 0 then
    raise exception 'non_valida:%', array_to_string(probs, ',') using errcode = 'P0001';
  end if;
  -- La reception può aggiungere persone a un viaggio già previsto (anche a un ritorno) e può inserire una
  -- corsa vicina a un altro viaggio (per esempio con un taxi), ma nello stesso viaggio mai più di 8 posti.
  perform pg_advisory_xact_lock(hashtext('shuttle_trip_' || p_date::text));
  dup := public.shuttle_duplicate_ride(p_room, p_date, p_time, p_direction, p_destination);
  if dup is not null then
    raise exception 'non_valida:Doppia prenotazione: la camera % ha già una corsa di % per % alle %. Per cambiare le persone annulla quella e inseriscila di nuovo.',
      trim(p_room), p_direction, public.shuttle_destination_name(p_destination), to_char(dup, 'HH24:MI') using errcode = 'P0001';
  end if;
  if public.shuttle_trip_problem(p_date, p_time, p_direction, p_destination, p_persons, 'reception') = 'posti_esauriti' then
    raise exception 'non_valida:Viaggio pieno. Con queste persone si superano i posti del mezzo (al massimo %).',
      (select least(seats, 8) from public.shuttle_settings where id = 1) using errcode = 'P0001';
  end if;
  insert into public.shuttle_rides (stay_id, room, reservation_id, service_date, ride_time, direction,
                                    destination_id, destination_name, persons, note, created_by)
  values (p_stay_id, trim(p_room), p_reservation_id, p_date, p_time, p_direction,
          p_destination, public.shuttle_destination_name(p_destination), p_persons,
          nullif(left(trim(coalesce(p_note, '')), 200), ''), 'reception')
  returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor, actor_user) values (r.id, 'creata', 'reception', auth.uid());
  return r;
end
$$;

create or replace function public.shuttle_cancel_ride(p_ride uuid)
returns public.shuttle_rides
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  r public.shuttle_rides;
begin
  perform public.shuttle_require_staff(array['reception']);
  select * into r from public.shuttle_rides where id = p_ride for update;
  if not found then raise exception 'non_valida' using errcode = 'P0001'; end if;
  if r.status not in ('richiesta', 'confermata', 'sul_posto') then
    raise exception 'stato_non_valido' using errcode = 'P0001';
  end if;
  update public.shuttle_rides
     set status = 'annullata', cancelled_at = now(), cancelled_by = 'reception', updated_at = now()
   where id = p_ride returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor, actor_user) values (r.id, 'annullata', 'reception', auth.uid());
  return r;
end
$$;

create or replace function public.shuttle_set_charge(p_ride uuid, p_decision text)
returns public.shuttle_rides
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  r public.shuttle_rides;
begin
  perform public.shuttle_require_staff(array['reception']);
  if p_decision not in ('da_valutare', 'addebitare', 'non_addebitare') then
    raise exception 'non_valida' using errcode = 'P0001';
  end if;
  select * into r from public.shuttle_rides where id = p_ride for update;
  if not found or r.status <> 'no_show' then
    raise exception 'stato_non_valido' using errcode = 'P0001';
  end if;
  update public.shuttle_rides set charge_decision = p_decision, updated_at = now()
   where id = p_ride returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor, actor_user, charge_decision)
  values (r.id, 'addebito', 'reception', auth.uid(), p_decision);
  return r;
end
$$;

-- ---------------------------------------------------------------------------
-- Autista (consentito anche alla reception, registrata come tale nel log)
-- ---------------------------------------------------------------------------

create or replace function public.shuttle_driver_message(p_ride uuid, p_kind text)
returns public.shuttle_rides
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  who     text := public.shuttle_require_staff();
  r       public.shuttle_rides;
  arrived timestamptz;
begin
  if p_kind not in ('arrivato', 'sette_minuti', 'traffico') then
    raise exception 'non_valida' using errcode = 'P0001';
  end if;
  select * into r from public.shuttle_rides where id = p_ride for update;
  if not found then raise exception 'non_valida' using errcode = 'P0001'; end if;
  if r.status not in ('richiesta', 'confermata', 'sul_posto') then
    raise exception 'stato_non_valido' using errcode = 'P0001';
  end if;
  -- L'attesa parte dal primo «Sono arrivato» e non si azzera con altri messaggi.
  arrived := coalesce(r.arrived_at, case when p_kind = 'arrivato' then now() end);
  update public.shuttle_rides set
    read_at         = coalesce(read_at, now()),
    last_message    = p_kind,
    last_message_at = now(),
    arrived_at      = arrived,
    status          = case when arrived is not null then 'sul_posto' else 'confermata' end,
    updated_at      = now()
  where id = p_ride returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor, actor_user, message)
  values (r.id, 'messaggio', public.shuttle_actor(who), auth.uid(), p_kind);
  return r;
end
$$;

-- Conferma di lettura (07/12/2026): quando l'autista apre un viaggio le sue richieste risultano lette e
-- l'ospite vede «L'autista ha visto la richiesta». Solo l'autista; una volta per corsa (read_at resta il primo).
create or replace function public.shuttle_driver_mark_read(p_rides uuid[])
returns integer
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  who text := public.shuttle_require_staff();
  n   integer;
begin
  if who <> 'autista' then return 0; end if;
  if coalesce(cardinality(p_rides), 0) > 50 then
    raise exception 'non_valida' using errcode = 'P0001';
  end if;
  with seen as (
    update public.shuttle_rides set read_at = now(), updated_at = now()
     where id = any (coalesce(p_rides, '{}'::uuid[])) and read_at is null
       and status in ('richiesta', 'confermata', 'sul_posto')
    returning id
  ), ev as (
    insert into public.shuttle_ride_events (ride_id, kind, actor, actor_user)
    select id, 'letta', 'autista', auth.uid() from seen
    returning 1
  )
  select count(*) into n from ev;
  return n;
end
$$;

create or replace function public.shuttle_driver_done(p_ride uuid)
returns public.shuttle_rides
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  who text := public.shuttle_require_staff();
  r   public.shuttle_rides;
begin
  select * into r from public.shuttle_rides where id = p_ride for update;
  if not found or r.status not in ('confermata', 'sul_posto') then
    raise exception 'stato_non_valido' using errcode = 'P0001';
  end if;
  update public.shuttle_rides set status = 'completata', completed_at = now(), updated_at = now()
   where id = p_ride returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor, actor_user)
  values (r.id, 'completata', public.shuttle_actor(who), auth.uid());
  return r;
end
$$;

create or replace function public.shuttle_driver_no_show(p_ride uuid)
returns public.shuttle_rides
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  who  text := public.shuttle_require_staff();
  r    public.shuttle_rides;
  wait int;
begin
  select wait_minutes into wait from public.shuttle_settings where id = 1;
  select * into r from public.shuttle_rides where id = p_ride for update;
  if not found or r.status <> 'sul_posto' then
    raise exception 'stato_non_valido' using errcode = 'P0001';
  end if;
  -- Controllo sull'orologio del server: l'attesa massima deve essere trascorsa.
  if now() < r.arrived_at + make_interval(mins => wait) then
    raise exception 'attesa_in_corso' using errcode = 'P0001';
  end if;
  update public.shuttle_rides
     set status = 'no_show', no_show_at = now(), charge_decision = 'da_valutare', updated_at = now()
   where id = p_ride returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor, actor_user)
  values (r.id, 'no_show', public.shuttle_actor(who), auth.uid());
  return r;
end
$$;

-- ---------------------------------------------------------------------------
-- Ospite (anonimo, camera + PIN → token di sessione)
-- ---------------------------------------------------------------------------

-- Restituisce un oggetto con "error" invece di sollevare eccezioni, così il tentativo fallito
-- resta registrato (un'eccezione annullerebbe anche l'insert del fallimento).
create or replace function public.shuttle_guest_login(p_room text)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  st    public.shuttle_stays;
  cfg   public.shuttle_settings;
  fails int;
  tok   uuid;
  rm    text := regexp_replace(coalesce(p_room, ''), '\s+', '', 'g');
  known boolean;
begin
  select * into cfg from public.shuttle_settings where id = 1;
  delete from public.shuttle_login_failures where at < now() - interval '1 day';
  select count(*) into fails from public.shuttle_login_failures
   where room = left(rm, 20) and at > now() - interval '10 minutes';
  if fails >= 5 then
    return json_build_object('error', 'troppi_tentativi');
  end if;

  known := exists (select 1 from jsonb_array_elements_text(cfg.rooms) r where r = rm);
  if known then
    select * into st from public.shuttle_stays
     where room = rm and revoked_at is null
       and public.shuttle_today() between valid_from and valid_until
     limit 1;
    -- Modalità «tutte le camere»: la camera si abilita da sola fino a domani.
    if not found and cfg.guest_access = 'tutte_le_camere' then
      update public.shuttle_stays set revoked_at = now() where room = rm and revoked_at is null;
      insert into public.shuttle_stays (room, source, valid_from, valid_until)
      values (rm, 'manuale', public.shuttle_today(), public.shuttle_today() + 1)
      returning * into st;
    end if;
  end if;
  if st.id is null then
    insert into public.shuttle_login_failures (room) values (left(rm, 20));
    return json_build_object('error', 'camera_non_attiva');
  end if;

  delete from public.shuttle_login_failures where room = rm;
  -- Al massimo 10 accessi in 10 minuti per soggiorno e 20 telefoni collegati: oltre, si chiede di riprovare.
  if (select count(*) from public.shuttle_guest_sessions
       where stay_id = st.id and created_at > now() - interval '10 minutes') >= 10 then
    return json_build_object('error', 'troppi_tentativi');
  end if;
  delete from public.shuttle_guest_sessions where last_seen_at < now() - interval '30 days';
  delete from public.shuttle_guest_sessions
   where stay_id = st.id
     and token not in (select token from public.shuttle_guest_sessions where stay_id = st.id
                        order by last_seen_at desc limit 19);
  insert into public.shuttle_guest_sessions (stay_id) values (st.id) returning token into tok;
  return json_build_object('token', tok, 'stay_id', st.id, 'room', st.room,
                           'persons', st.persons, 'valid_until', st.valid_until);
end
$$;

create or replace function public.shuttle_guest_stay(p_token uuid)
returns public.shuttle_stays
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  st public.shuttle_stays;
begin
  select s.* into st
    from public.shuttle_guest_sessions g
    join public.shuttle_stays s on s.id = g.stay_id
   where g.token = p_token and s.revoked_at is null
     and public.shuttle_today() between s.valid_from and s.valid_until;
  if not found then
    raise exception 'sessione_scaduta' using errcode = 'P0001';
  end if;
  update public.shuttle_guest_sessions set last_seen_at = now() where token = p_token;
  return st;
end
$$;

create or replace function public.shuttle_guest_settings(p_token uuid)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  s public.shuttle_settings;
begin
  perform public.shuttle_guest_stay(p_token);
  select * into s from public.shuttle_settings where id = 1;
  return json_build_object(
    'destinations', s.destinations, 'seats', s.seats, 'waitMinutes', s.wait_minutes,
    'serviceStart', to_char(s.service_start, 'HH24:MI'), 'serviceEnd', to_char(s.service_end, 'HH24:MI'),
    'minLeadMinutes', s.min_lead_minutes, 'receptionPhone', s.reception_phone,
    'pickupGapMinutes', s.pickup_gap_minutes,
    'pauseStart', coalesce(to_char(s.pause_start, 'HH24:MI'), ''), 'pauseEnd', coalesce(to_char(s.pause_end, 'HH24:MI'), ''),
    'taxiName', s.taxi_name, 'taxiPhone', s.taxi_phone, 'updatedAt', s.updated_at);
end
$$;

create or replace function public.shuttle_guest_rides(p_token uuid)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  st public.shuttle_stays := public.shuttle_guest_stay(p_token);
begin
  return coalesce((
    select json_agg(to_jsonb(r) - 'reservation_id' order by r.service_date, r.ride_time)
      from public.shuttle_rides r
     where r.stay_id = st.id and r.service_date >= public.shuttle_today()
  ), '[]'::json);
end
$$;

-- Viaggi già prenotati in una data, senza camere: l'ospite sceglie un orario libero.
-- I ritorni hanno un punto di ritiro «riservato:…»: per la pagina dell'ospite non coincide mai con il suo,
-- quindi quell'orario risulta occupato e non viene proposto come viaggio da condividere (al ritorno
-- aggiunge persone solo la reception).
create or replace function public.shuttle_guest_busy(p_token uuid, p_date date)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public.shuttle_guest_stay(p_token);
  return coalesce((
    select json_agg(json_build_object('time', to_char(t.ride_time, 'HH24:MI'), 'pickup', t.pickup, 'persons', t.persons)
                    order by t.ride_time, t.pickup)
      from (select r.ride_time,
                   -- andata: «hotel>impianto» (si viaggia insieme solo verso lo stesso impianto); ritorno riservato.
                   case when r.direction = 'andata' then 'hotel>' || r.destination_id else 'riservato:' || r.destination_id end as pickup,
                   sum(r.persons)::int as persons
              from public.shuttle_rides r
             where r.service_date = p_date and r.status in ('richiesta', 'confermata', 'sul_posto')
             group by 1, 2) t
  ), '[]'::json);
end
$$;

create or replace function public.shuttle_guest_create_ride(
  p_token uuid, p_date date, p_time time, p_direction text, p_destination text,
  p_persons int, p_note text, p_conditions boolean
)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  st    public.shuttle_stays := public.shuttle_guest_stay(p_token);
  probs text[];
  trip  text;
  r     public.shuttle_rides;
begin
  if p_direction not in ('andata', 'ritorno') then
    raise exception 'non_valida' using errcode = 'P0001';
  end if;
  probs := public.shuttle_ride_problems(p_date, p_time, p_destination, p_persons, p_conditions,
                                        'ospite', st.valid_from, st.valid_until);
  if cardinality(probs) > 0 then
    raise exception 'non_valida:%', array_to_string(probs, ',') using errcode = 'P0001';
  end if;
  -- Contro le prenotazioni a raffica: al massimo 4 corse aperte per camera nello stesso giorno
  -- (andata e ritorno due volte). Oltre, solo la reception (MAX_GUEST_OPEN_RIDES_PER_DAY in rules.ts).
  if (select count(*) from public.shuttle_rides
       where stay_id = st.id and service_date = p_date
         and status in ('richiesta', 'confermata', 'sul_posto')) >= 4 then
    raise exception 'non_valida:troppe_corse' using errcode = 'P0001';
  end if;
  -- Un ospite alla volta per giorno: due prenotazioni contemporanee non possono superare il controllo insieme.
  perform pg_advisory_xact_lock(hashtext('shuttle_trip_' || p_date::text));
  -- La stessa camera non prenota due volte lo stesso viaggio (doppio tocco, due telefoni, o dopo aver chiuso l'app).
  if public.shuttle_duplicate_ride(st.room, p_date, p_time, p_direction, p_destination) is not null then
    raise exception 'non_valida:gia_prenotata' using errcode = 'P0001';
  end if;
  trip := public.shuttle_trip_problem(p_date, p_time, p_direction, p_destination, p_persons, 'ospite');
  if trip is not null then
    raise exception 'non_valida:%', trip using errcode = 'P0001';
  end if;
  insert into public.shuttle_rides (stay_id, room, reservation_id, service_date, ride_time, direction,
                                    destination_id, destination_name, persons, note, created_by,
                                    conditions_accepted_at)
  values (st.id, st.room, st.reservation_id, p_date, p_time, p_direction,
          p_destination, public.shuttle_destination_name(p_destination), p_persons,
          nullif(left(trim(coalesce(p_note, '')), 200), ''), 'ospite', now())
  returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor) values (r.id, 'creata', 'ospite');
  return to_jsonb(r) - 'reservation_id';
end
$$;

create or replace function public.shuttle_guest_cancel_ride(p_token uuid, p_ride uuid)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  st public.shuttle_stays := public.shuttle_guest_stay(p_token);
  r  public.shuttle_rides;
begin
  select * into r from public.shuttle_rides where id = p_ride and stay_id = st.id for update;
  if not found then raise exception 'non_autorizzato' using errcode = 'P0001'; end if;
  -- L'ospite cancella finché l'autista non ha avvisato di essere arrivato (stessa regola di canGuestCancel).
  if r.status not in ('richiesta', 'confermata') then raise exception 'stato_non_valido' using errcode = 'P0001'; end if;
  update public.shuttle_rides
     set status = 'annullata', cancelled_at = now(), cancelled_by = 'ospite', updated_at = now()
   where id = p_ride returning * into r;
  insert into public.shuttle_ride_events (ride_id, kind, actor) values (r.id, 'annullata', 'ospite');
  return to_jsonb(r) - 'reservation_id';
end
$$;

-- ---------------------------------------------------------------------------
-- Permessi sulle funzioni
-- ---------------------------------------------------------------------------

do $$
declare
  f record;
  guest_fns text[] := array['shuttle_guest_login', 'shuttle_guest_settings', 'shuttle_guest_rides',
                            'shuttle_guest_busy', 'shuttle_guest_create_ride', 'shuttle_guest_cancel_ride'];
  staff_fns text[] := array['shuttle_role', 'shuttle_save_settings', 'shuttle_enable_room', 'shuttle_sync_rooms',
                            'shuttle_revoke_stay', 'shuttle_staff_login', 'shuttle_staff_logout', 'shuttle_set_pin',
                            'shuttle_staff_devices', 'shuttle_disconnect',
                            'shuttle_pins_list', 'shuttle_pin_save', 'shuttle_pin_delete', 'shuttle_pin_set_push', 'shuttle_pin_set_days', 'shuttle_set_duty',
                            'shuttle_pin_failures_info', 'shuttle_clear_pin_failures',
                            'shuttle_reception_create_ride', 'shuttle_cancel_ride', 'shuttle_set_charge',
                            'shuttle_driver_message', 'shuttle_driver_mark_read', 'shuttle_driver_done', 'shuttle_driver_no_show',
                            -- da supabase/pushover.sql, se installato (controlla che sia la reception):
                            'shuttle_push_test'];
begin
  for f in
    select p.oid::regprocedure as sig, p.proname
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname like 'shuttle\_%'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname = any (guest_fns) then
      execute format('grant execute on function %s to anon, authenticated', f.sig);
    elsif f.proname = any (staff_fns) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end
$$;

-- shuttle_role() è usata dentro le policy RLS: deve restare eseguibile da authenticated (vedi sopra).

-- ---------------------------------------------------------------------------
-- Tempo reale per reception e autista
-- ---------------------------------------------------------------------------

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin
      alter publication supabase_realtime add table public.shuttle_rides;
    exception when duplicate_object then null;
    end;
    begin
      alter publication supabase_realtime add table public.shuttle_stays;
    exception when duplicate_object then null;
    end;
  end if;
end
$$;

-- ---------------------------------------------------------------------------
-- PIN (4 cifre, tutti diversi) dall'SQL Editor; non salvare i PIN in nessun file del repository:
--   select public.shuttle_admin_set_pin('reception', '<PIN reception>');
--   select public.shuttle_admin_set_pin('autista',   '<PIN autista 1>', 1);
--   select public.shuttle_admin_set_pin('autista',   '<PIN autista 2>', 2);   -- facoltativo
--   select public.shuttle_admin_set_pin('autista',   '<PIN autista 3>', 3);   -- facoltativo
-- Togliere un autista (e scollegare i suoi dispositivi):
--   delete from public.shuttle_access where role = 'autista' and slot = 3;
--   delete from public.shuttle_staff  where role = 'autista' and slot = 3;
-- Poi in Authentication → Sign In / Providers attivare «Allow anonymous sign-ins».
-- I PIN si gestiscono anche dalla reception: Impostazioni → Accessi → «Gestisci i PIN» (pagina pin/).
-- ---------------------------------------------------------------------------
