-- =====================================================================================================
-- Shuttle Hartmann · avvisi Pushover sul telefono degli autisti (dal 07/12/2026)
--
-- Perché: una pagina web non può suonare a telefono bloccato o in tasca. Una notifica Pushover sì.
-- Cosa manda:
--   🆕 nuova corsa e ❌ corsa annullata → a chi guida oggi (cambio del giorno, o programma settimanale nella
--      pagina dei PIN; se nessuno, a tutti gli autisti con Pushover); anche alla reception (senza allarme);
--   🚐 PARTI ORA 5 minuti prima di un viaggio ancora da confermare → solo autisti, priorità EMERGENZA:
--      suona di nuovo ogni 30 secondi finché l'autista non tocca «Conferma» o «Sto andando» nell'app
--      (al massimo 10 minuti).
--   Fuori dall'orario del servizio (Impostazioni, da 1 ora prima dell'inizio a 30 minuti dopo la fine) i
--   messaggi arrivano muti, senza suono: di notte il telefono non suona.
-- Privacy: solo orario, percorso, camere e persone. Mai nomi degli ospiti né note.
--
-- Da lanciare nell'SQL Editor di Supabase DOPO schema.sql. Si può rilanciare.
-- Il token dell'applicazione Pushover NON sta in questo file: si salva nel Vault di Supabase (cifrato) con
--   select * from public.shuttle_pushover_setup('TOKEN-DELL-APPLICAZIONE');
-- I codici utente delle persone li inserisce la reception nella pagina dei PIN (pin/).
-- Per spegnere: select cron.unschedule('shuttle-pushover');
--               drop trigger if exists shuttle_push_ride on public.shuttle_rides;
-- =====================================================================================================

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- Un invio per corsa e tipo: niente doppioni.
create table if not exists public.shuttle_push_log (
  ride_id uuid not null references public.shuttle_rides (id) on delete cascade,
  kind    text not null check (kind in ('nuova', 'annullata', 'partenza')),
  sent_at timestamptz not null default now(),
  primary key (ride_id, kind)
);
alter table public.shuttle_push_log enable row level security;
revoke all on public.shuttle_push_log from anon, authenticated;

-- Token dell'applicazione nel Vault di Supabase ('shuttle_pushover_token').
create or replace function public.shuttle_push_token()
returns text
language sql stable security definer
set search_path = public, pg_temp
as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'shuttle_pushover_token' order by created_at desc limit 1
$$;

-- Destinatari (codici separati da virgola, al massimo 50). 'autisti': 1) l'autista scelto a mano per oggi
-- («Di turno oggi»), 2) altrimenti chi guida oggi secondo il programma settimanale, 3) se nessuno, tutti gli
-- autisti con Pushover (una corsa non resta mai senza avviso). 'reception' = la reception con Pushover.
create or replace function public.shuttle_push_users(p_who text)
returns text
language sql stable security definer
set search_path = public, pg_temp
as $$
  with duty as (
    select a.pushover_user
      from public.shuttle_settings st
      join public.shuttle_access a on a.role = 'autista' and a.slot = st.duty_slot
     where st.duty_date = (now() at time zone 'Europe/Rome')::date and a.pushover_user is not null
  )
  , week as (
    select a.pushover_user from public.shuttle_access a
     where a.role = 'autista' and a.pushover_user is not null
       and extract(isodow from (now() at time zone 'Europe/Rome'))::smallint = any (coalesce(a.work_days, '{}'))
  )
  select nullif(string_agg(u, ','), '') from (
    select pushover_user as u from duty where p_who = 'autisti'
    union
    select pushover_user from week where p_who = 'autisti' and not exists (select 1 from duty)
    union
    select a.pushover_user from public.shuttle_access a
     where p_who = 'autisti' and a.role = 'autista' and a.pushover_user is not null
       and not exists (select 1 from duty) and not exists (select 1 from week)
    union
    select a.pushover_user from public.shuttle_access a
     where p_who = 'reception' and a.role = 'reception' and a.pushover_user is not null
    limit 50
  ) x
$$;

-- Fuori servizio = da 30 minuti dopo la fine a 1 ora prima dell'inizio (orari delle Impostazioni).
create or replace function public.shuttle_push_quiet()
returns boolean
language sql stable
set search_path = public, pg_temp
as $$
  -- In minuti dall'inizio del giorno, senza «girare» oltre la mezzanotte.
  select not (extract(epoch from (now() at time zone 'Europe/Rome')::time) / 60
              between greatest(0, extract(epoch from s.service_start) / 60 - 60)
                  and least(1440, extract(epoch from s.service_end) / 60 + 30))
    from public.shuttle_settings s where s.id = 1
$$;

-- Invio (asincrono, con pg_net). Senza token o destinatari non fa nulla.
create or replace function public.shuttle_push_send(p_users text, p_title text, p_message text,
                                                     p_priority int default 0, p_sound text default null,
                                                     p_tags text default null)
returns bigint
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  tok  text := public.shuttle_push_token();
  body jsonb;
begin
  if tok is null or p_users is null or coalesce(p_message, '') = '' then
    return null;
  end if;
  body := jsonb_build_object(
    'token', tok, 'user', p_users, 'title', left(p_title, 250), 'message', left(p_message, 1024),
    'priority', p_priority,
    'url', 'https://alpstay.github.io/ShuttleHartmann/#/autista', 'url_title', 'Apri l''app autista');
  if p_sound is not null then body := body || jsonb_build_object('sound', p_sound); end if;
  if p_priority = 2 then
    body := body || jsonb_build_object('retry', 30, 'expire', 600);
    if p_tags is not null then body := body || jsonb_build_object('tags', p_tags); end if;
  end if;
  return net.http_post(
    url                  := 'https://api.pushover.net/1/messages.json',
    body                 := body,
    headers              := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 10000);
end
$$;

-- Ferma l'allarme di una corsa (tag = id della corsa senza trattini).
create or replace function public.shuttle_push_cancel(p_ride uuid)
returns bigint
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  tok text := public.shuttle_push_token();
begin
  if tok is null then return null; end if;
  return net.http_post(
    url     := 'https://api.pushover.net/1/receipts/cancel_by_tag/r' || replace(p_ride::text, '-', '') || '.json',
    body    := jsonb_build_object('token', tok),
    headers := '{"Content-Type": "application/json"}'::jsonb);
end
$$;

-- Testi -------------------------------------------------------------------------------------------------
create or replace function public.shuttle_push_day(p_date date)
returns text
language sql stable
set search_path = public, pg_temp
as $$
  select case p_date - (now() at time zone 'Europe/Rome')::date
           when 0 then 'oggi' when 1 then 'domani' else to_char(p_date, 'DD.MM') end
$$;

-- «Hotel → Seceda» oppure «Seceda → Hotel» con il punto di ritiro dell'impianto (dalle impostazioni).
create or replace function public.shuttle_push_route(p_direction text, p_destination_id text, p_destination_name text)
returns text
language sql stable
set search_path = public, pg_temp
as $$
  select case when p_direction = 'andata' then 'Hotel → ' || p_destination_name
              else p_destination_name || ' → Hotel' end
      || coalesce(case when p_direction = 'ritorno' then
           (select E'\nRitiro: ' || nullif(d ->> 'meetingPoint', '')
              from public.shuttle_settings s, jsonb_array_elements(s.destinations) d
             where d ->> 'id' = p_destination_id limit 1) end, '')
$$;

create or replace function public.shuttle_push_room(p_room text)
returns text
language sql immutable
as $$
  select case when p_room = 'EXTRA' then 'extra' else p_room end
$$;

-- Nuova corsa, corsa annullata, e stop dell'allarme quando l'autista conferma -----------------------------
create or replace function public.shuttle_push_on_ride()
returns trigger
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  k     text;
  title text;
  body  text;
  quiet boolean := coalesce(public.shuttle_push_quiet(), false);
begin
  -- «Sto andando» (o la corsa si chiude): l'allarme «Parti ora» di quella corsa smette di suonare.
  if tg_op = 'UPDATE' and old.status = 'richiesta' and new.status <> 'richiesta'
     and exists (select 1 from public.shuttle_push_log l where l.ride_id = new.id and l.kind = 'partenza') then
    perform public.shuttle_push_cancel(new.id);
  end if;

  if tg_op = 'INSERT' and new.status in ('richiesta', 'confermata') then
    k := 'nuova';     title := '🆕 Nuova corsa · ';
  elsif tg_op = 'UPDATE' and new.status = 'annullata' and old.status is distinct from 'annullata' then
    k := 'annullata'; title := '❌ Corsa annullata · ';
  else
    return new;
  end if;
  if new.service_date < (now() at time zone 'Europe/Rome')::date then
    return new;
  end if;
  insert into public.shuttle_push_log (ride_id, kind) values (new.id, k) on conflict do nothing;
  if found then
    title := title || public.shuttle_push_day(new.service_date) || ' ' || to_char(new.ride_time, 'HH24:MI');
    body  := public.shuttle_push_route(new.direction, new.destination_id, new.destination_name)
             || E'\n' || case when new.room = 'EXTRA' then 'extra' else 'camera ' || new.room end
             || ' · ' || new.persons || ' pers.';
    perform public.shuttle_push_send(public.shuttle_push_users('autisti'), title, body,
                                     case when quiet then -1 else 1 end);
    perform public.shuttle_push_send(public.shuttle_push_users('reception'), title, body,
                                     case when quiet then -1 else 0 end);
  end if;
  return new;
exception when others then
  -- Un problema di Pushover non deve mai bloccare una prenotazione.
  return new;
end
$$;

drop trigger if exists shuttle_push_ride on public.shuttle_rides;
create trigger shuttle_push_ride
  after insert or update of status on public.shuttle_rides
  for each row execute function public.shuttle_push_on_ride();

-- «Parti ora»: ogni minuto, viaggi di oggi fra 5 minuti (fino a 30 minuti di ritardo) ancora da confermare.
-- Un viaggio = stesso orario, stessa direzione e stesso impianto (come nell'app): un solo allarme.
create or replace function public.shuttle_push_tick()
returns integer
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  loc  timestamp := now() at time zone 'Europe/Rome';
  t    record;
  mins integer;
  n    integer := 0;
begin
  for t in
    select r.service_date, r.ride_time, r.direction, r.destination_id, min(r.destination_name) as dest,
           string_agg(public.shuttle_push_room(r.room), ', ' order by r.room) as rooms,
           count(*) as nrooms, sum(r.persons) as persons, array_agg(r.id) as ids,
           string_agg('r' || replace(r.id::text, '-', ''), ',') as tags
      from public.shuttle_rides r
     where r.service_date = loc::date
       and r.status = 'richiesta'
       and r.service_date + r.ride_time between loc - interval '30 minutes' and loc + interval '5 minutes'
       and not exists (select 1 from public.shuttle_push_log l where l.ride_id = r.id and l.kind = 'partenza')
     group by r.service_date, r.ride_time, r.direction, r.destination_id
     order by r.ride_time
  loop
    insert into public.shuttle_push_log (ride_id, kind) select unnest(t.ids), 'partenza' on conflict do nothing;
    mins := ceil(extract(epoch from (t.service_date + t.ride_time) - loc) / 60.0)::int;
    perform public.shuttle_push_send(
      public.shuttle_push_users('autisti'),
      '🚐 PARTI ORA · ' || to_char(t.ride_time, 'HH24:MI') || ' ('
        || case when mins > 0 then 'fra ' || mins || ' min' when mins = 0 then 'adesso' else 'in ritardo di ' || -mins || ' min' end || ')',
      public.shuttle_push_route(t.direction, t.destination_id, t.dest)
        || E'\n' || case when t.nrooms = 1 then 'camera ' else 'camere ' end || t.rooms || ' · ' || t.persons || ' pers.'
        || E'\nConferma qui per fermare l''allarme, oppure «Sto andando» nell''app.',
      2, 'siren', t.tags);
    n := n + 1;
  end loop;
  return n;
end
$$;

-- Prova dalla pagina dei PIN (solo reception): una notifica normale alla persona scelta.
create or replace function public.shuttle_push_test(p_role text, p_slot int)
returns json
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  k text;
begin
  perform public.shuttle_require_staff(array['reception']);
  if public.shuttle_push_token() is null then
    raise exception 'non_valida:Avvisi Pushover non ancora attivi: manca il token dell''applicazione in Supabase.' using errcode = 'P0001';
  end if;
  select pushover_user into k from public.shuttle_access where role = p_role and slot = p_slot;
  if k is null then
    raise exception 'non_valida:Prima inserisci il codice Pushover di questa persona.' using errcode = 'P0001';
  end if;
  perform public.shuttle_push_send(k, '🔔 Prova Shuttle Hartmann',
    'Se leggi questo messaggio, gli avvisi delle corse arrivano su questo telefono.', 0);
  return json_build_object('sent', true);
end
$$;

-- Configurazione: salva il token nel Vault e manda una prova a chi ha già il codice Pushover.
create or replace function public.shuttle_pushover_setup(p_token text default null)
returns table (passo text, dettaglio text)
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  t   text := nullif(trim(coalesce(p_token, '')), '');
  sid uuid;
  who text;
  n   int;
begin
  if t is not null then
    if t !~ '^[A-Za-z0-9]{30}$' then
      return query select 'Token non valido'::text,
        'Il token dell''applicazione ha 30 lettere e numeri: copialo da pushover.net, pagina dell''applicazione «Shuttle Hartmann».'::text;
      return;
    end if;
    select id into sid from vault.secrets where name = 'shuttle_pushover_token' limit 1;
    if sid is null then
      perform vault.create_secret(t, 'shuttle_pushover_token', 'Shuttle Hartmann · token applicazione Pushover');
    else
      perform vault.update_secret(sid, t);
    end if;
  end if;
  if public.shuttle_push_token() is null then
    return query select 'Manca il token'::text, 'Lancia: select * from public.shuttle_pushover_setup(''TOKEN-DELL-APPLICAZIONE'');'::text;
    return;
  end if;
  select count(*), string_agg(coalesce(label, initcap(role) || ' ' || slot), ', ' order by role desc, slot)
    into n, who from public.shuttle_access where pushover_user is not null;
  if n = 0 then
    return query select 'Token salvato'::text,
      'Ora la reception inserisce i codici Pushover nella pagina dei PIN (Impostazioni → Accessi → Gestisci i PIN dello staff) e prova con «Prova avviso».'::text;
    return;
  end if;
  perform public.shuttle_push_send(
    (select string_agg(pushover_user, ',') from public.shuttle_access where pushover_user is not null),
    '✅ Shuttle Hartmann collegato', 'Da ora qui arrivano gli avvisi delle corse.', 0);
  return query select 'Token salvato e prova inviata'::text, ('Messaggio di prova a: ' || who || '. Controllate i telefoni.')::text;
end
$$;

-- Ogni minuto il controllo dei «Parti ora».
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'shuttle-pushover';
  perform cron.schedule('shuttle-pushover', '* * * * *', 'select public.shuttle_push_tick()');
end
$$;

-- Solo SQL Editor, trigger e cron. Eccezione: la prova dalla pagina dei PIN (controlla che sia la reception).
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.shuttle_push_token()', 'public.shuttle_push_users(text)', 'public.shuttle_push_quiet()',
    'public.shuttle_push_send(text, text, text, int, text, text)', 'public.shuttle_push_cancel(uuid)',
    'public.shuttle_push_day(date)', 'public.shuttle_push_route(text, text, text)', 'public.shuttle_push_room(text)',
    'public.shuttle_push_on_ride()', 'public.shuttle_push_tick()', 'public.shuttle_pushover_setup(text)',
    'public.shuttle_push_test(text, int)']
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  grant execute on function public.shuttle_push_test(text, int) to authenticated;
end
$$;
