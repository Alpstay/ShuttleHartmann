-- =====================================================================================================
-- Shuttle Hartmann · avvisi Telegram per gli autisti (dal 07/12/2026)
--
-- Perché: una pagina web non può suonare a telefono bloccato o in tasca. Un messaggio Telegram sì.
-- Cosa manda, al gruppo degli autisti:
--   🆕 nuova corsa (prenotata dall'ospite o dalla reception)
--   ❌ corsa annullata
--   🚐 «Parti ora» 5 minuti prima, finché l'autista non tocca «Sto andando» (una volta per viaggio)
-- Privacy: solo orario, impianto, camere e persone. Mai nomi degli ospiti né note.
--
-- Da lanciare nell'SQL Editor di Supabase DOPO schema.sql. Si può rilanciare.
-- Il token del bot e il gruppo NON stanno in questo file: si salvano nel Vault di Supabase (cifrato) con
--   select * from public.shuttle_telegram_setup('IL-TOKEN-DI-BOTFATHER');   -- 1ª volta: salva il token
--   select * from public.shuttle_telegram_setup();                          -- 2ª volta: trova il gruppo,
--                                                                           -- lo collega e manda una prova
-- Se il bot è in più gruppi: select * from public.shuttle_telegram_setup(p_chat => '-100…');
-- Per spegnere gli avvisi:   select cron.unschedule('shuttle-telegram');
--                            drop trigger if exists shuttle_telegram_ride on public.shuttle_rides;
-- =====================================================================================================

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- Un invio per corsa e tipo: niente doppioni se la pagina o il controllo al minuto ripassano.
create table if not exists public.shuttle_telegram_log (
  ride_id uuid not null references public.shuttle_rides (id) on delete cascade,
  kind    text not null check (kind in ('nuova', 'annullata', 'partenza')),
  sent_at timestamptz not null default now(),
  primary key (ride_id, kind)
);
-- Stato della configurazione (richiesta getUpdates in corso). Nessun segreto qui.
create table if not exists public.shuttle_telegram_state (
  key   text primary key,
  value text
);
alter table public.shuttle_telegram_log enable row level security;
alter table public.shuttle_telegram_state enable row level security;
revoke all on public.shuttle_telegram_log, public.shuttle_telegram_state from anon, authenticated;

-- Segreti nel Vault di Supabase: 'shuttle_telegram_token' (bot) e 'shuttle_telegram_chat' (gruppo).
create or replace function public.shuttle_telegram_secret(p_name text)
returns text
language sql stable security definer
set search_path = public, pg_temp
as $$
  select decrypted_secret from vault.decrypted_secrets where name = p_name order by created_at desc limit 1
$$;

create or replace function public.shuttle_telegram_store(p_name text, p_value text)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  sid uuid;
begin
  select id into sid from vault.secrets where name = p_name limit 1;
  if sid is null then
    perform vault.create_secret(p_value, p_name, 'Shuttle Hartmann · avvisi Telegram');
  else
    perform vault.update_secret(sid, p_value);
  end if;
end
$$;

-- Invio al gruppo (asincrono, con pg_net). Senza token o gruppo non fa nulla.
create or replace function public.shuttle_telegram_send(p_text text, p_chat text default null)
returns bigint
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  tok  text := public.shuttle_telegram_secret('shuttle_telegram_token');
  chat text := coalesce(p_chat, public.shuttle_telegram_secret('shuttle_telegram_chat'));
begin
  if tok is null or chat is null or coalesce(p_text, '') = '' then
    return null;
  end if;
  return net.http_post(
    url                  := 'https://api.telegram.org/bot' || tok || '/sendMessage',
    body                 := jsonb_build_object('chat_id', chat, 'text', p_text, 'disable_web_page_preview', true),
    headers              := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 10000
  );
end
$$;

-- Testi -----------------------------------------------------------------------------------------------
create or replace function public.shuttle_telegram_day(p_date date)
returns text
language sql stable
set search_path = public, pg_temp
as $$
  select case p_date - (now() at time zone 'Europe/Rome')::date
           when 0 then 'oggi' when 1 then 'domani' else to_char(p_date, 'DD.MM') end
$$;

-- «Hotel → Seceda» oppure «Seceda → Hotel» con il punto di ritiro dell'impianto (dalle impostazioni).
create or replace function public.shuttle_telegram_route(p_direction text, p_destination_id text, p_destination_name text)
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

create or replace function public.shuttle_telegram_room(p_room text)
returns text
language sql immutable
as $$
  select case when p_room = 'EXTRA' then 'extra' else p_room end
$$;

-- Nuova corsa / corsa annullata --------------------------------------------------------------------------
create or replace function public.shuttle_telegram_on_ride()
returns trigger
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  k    text;
  head text;
begin
  if tg_op = 'INSERT' and new.status in ('richiesta', 'confermata') then
    k := 'nuova';     head := '🆕 Nuova corsa';
  elsif tg_op = 'UPDATE' and new.status = 'annullata' and old.status is distinct from 'annullata' then
    k := 'annullata'; head := '❌ Corsa annullata';
  else
    return new;
  end if;
  if new.service_date < (now() at time zone 'Europe/Rome')::date then
    return new;
  end if;
  insert into public.shuttle_telegram_log (ride_id, kind) values (new.id, k) on conflict do nothing;
  if found then
    perform public.shuttle_telegram_send(
      head || ' · ' || public.shuttle_telegram_day(new.service_date) || ' ' || to_char(new.ride_time, 'HH24:MI') || E'\n'
      || public.shuttle_telegram_route(new.direction, new.destination_id, new.destination_name)
      || E'\n' || case when new.room = 'EXTRA' then 'extra' else 'camera ' || new.room end
      || ' · ' || new.persons || ' pers.'
      || case when k = 'nuova' then E'\nApri: https://alpstay.github.io/ShuttleHartmann/#/autista' else '' end);
  end if;
  return new;
exception when others then
  -- Un problema di Telegram non deve mai bloccare una prenotazione.
  return new;
end
$$;

drop trigger if exists shuttle_telegram_ride on public.shuttle_rides;
create trigger shuttle_telegram_ride
  after insert or update of status on public.shuttle_rides
  for each row execute function public.shuttle_telegram_on_ride();

-- «Parti ora»: ogni minuto, viaggi di oggi fra 5 minuti (fino a 30 minuti di ritardo) ancora da confermare.
-- Un viaggio = stesso orario, stessa direzione e stesso impianto (come nell'app): un solo messaggio.
create or replace function public.shuttle_telegram_tick()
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
           string_agg(public.shuttle_telegram_room(r.room), ', ' order by r.room) as rooms,
           count(*) as nrooms, sum(r.persons) as persons, array_agg(r.id) as ids
      from public.shuttle_rides r
     where r.service_date = loc::date
       and r.status = 'richiesta'
       and r.service_date + r.ride_time between loc - interval '30 minutes' and loc + interval '5 minutes'
       and not exists (select 1 from public.shuttle_telegram_log l where l.ride_id = r.id and l.kind = 'partenza')
     group by r.service_date, r.ride_time, r.direction, r.destination_id
     order by r.ride_time
  loop
    insert into public.shuttle_telegram_log (ride_id, kind) select unnest(t.ids), 'partenza' on conflict do nothing;
    mins := ceil(extract(epoch from (t.service_date + t.ride_time) - loc) / 60.0)::int;
    perform public.shuttle_telegram_send(
      '🚐 PARTI ORA · ' || to_char(t.ride_time, 'HH24:MI') || ' ('
      || case when mins > 0 then 'fra ' || mins || ' min' when mins = 0 then 'adesso' else 'in ritardo di ' || -mins || ' min' end
      || E')\n' || public.shuttle_telegram_route(t.direction, t.destination_id, t.dest)
      || E'\n' || case when t.nrooms = 1 then 'camera ' else 'camere ' end || t.rooms || ' · ' || t.persons || ' pers.'
      || E'\nApri: https://alpstay.github.io/ShuttleHartmann/#/autista');
    n := n + 1;
  end loop;
  return n;
end
$$;

-- Configurazione guidata -------------------------------------------------------------------------------
-- 1ª chiamata con il token: lo salva nel Vault e chiede a Telegram i gruppi del bot.
-- 2ª chiamata senza argomenti (dopo qualche secondo): legge la risposta, collega il gruppo se è uno solo e
-- manda un messaggio di prova. Con p_chat si sceglie il gruppo a mano.
create or replace function public.shuttle_telegram_setup(p_token text default null, p_chat text default null)
returns table (passo text, dettaglio text)
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  tok   text;
  req   bigint;
  resp  record;
  chats jsonb;
  one   jsonb;
begin
  if nullif(trim(p_token), '') is not null then
    if trim(p_token) !~ '^[0-9]+:[A-Za-z0-9_-]{20,}$' then
      return query select 'Token non valido'::text, 'Copia di nuovo la riga che ti ha dato BotFather (numeri, due punti, lettere).'::text;
      return;
    end if;
    perform public.shuttle_telegram_store('shuttle_telegram_token', trim(p_token));
  end if;
  tok := public.shuttle_telegram_secret('shuttle_telegram_token');
  if tok is null then
    return query select 'Manca il token'::text, 'Lancia: select * from public.shuttle_telegram_setup(''IL-TOKEN-DI-BOTFATHER'');'::text;
    return;
  end if;

  if nullif(trim(p_chat), '') is not null then
    perform public.shuttle_telegram_store('shuttle_telegram_chat', trim(p_chat));
    perform public.shuttle_telegram_send('✅ Shuttle Hartmann collegato: qui arrivano gli avvisi delle corse.');
    return query select 'Gruppo collegato'::text, ('Messaggio di prova inviato al gruppo ' || trim(p_chat) || '. Controllate i telefoni.')::text;
    return;
  end if;

  -- Risposta alla richiesta precedente?
  select value::bigint into req from public.shuttle_telegram_state where key = 'getUpdates';
  if req is not null and p_token is null then
    select r.status_code, r.content, r.timed_out, r.error_msg into resp from net._http_response r where r.id = req;
    if not found then
      return query select 'In attesa di Telegram'::text, 'Rilancia la stessa riga tra qualche secondo.'::text;
      return;
    end if;
    delete from public.shuttle_telegram_state where key = 'getUpdates';
    if resp.status_code is distinct from 200 then
      return query select 'Telegram non risponde'::text,
        ('Codice ' || coalesce(resp.status_code::text, '-') || ' ' || coalesce(resp.error_msg, left(resp.content, 200), '')
         || '. Se dice Unauthorized il token è sbagliato: rilancia con il token giusto.')::text;
      return;
    end if;
    select coalesce(jsonb_agg(distinct c), '[]'::jsonb) into chats
      from jsonb_array_elements(resp.content::jsonb -> 'result') u,
           lateral (select coalesce(u -> 'message' -> 'chat', u -> 'my_chat_member' -> 'chat', u -> 'channel_post' -> 'chat') as c) x
     where c is not null and c ->> 'type' in ('group', 'supergroup');
    if jsonb_array_length(chats) = 0 then
      return query select 'Nessun gruppo trovato'::text,
        'Nel gruppo degli autisti scrivete /start@NomeDelBot, poi rilanciate: select * from public.shuttle_telegram_setup();'::text;
      return;
    elsif jsonb_array_length(chats) = 1 then
      one := chats -> 0;
      perform public.shuttle_telegram_store('shuttle_telegram_chat', one ->> 'id');
      perform public.shuttle_telegram_send('✅ Shuttle Hartmann collegato: qui arrivano gli avvisi delle corse.');
      return query select 'Gruppo collegato'::text,
        ('«' || coalesce(one ->> 'title', '?') || '»: messaggio di prova inviato. Controllate i telefoni.')::text;
      return;
    else
      return query select 'Più gruppi: scegline uno'::text,
        ('«' || (c ->> 'title') || '» → select * from public.shuttle_telegram_setup(p_chat => ''' || (c ->> 'id') || ''');')::text
        from jsonb_array_elements(chats) c;
      return;
    end if;
  end if;

  req := net.http_get(url := 'https://api.telegram.org/bot' || tok || '/getUpdates?allowed_updates=%5B%22message%22%2C%22my_chat_member%22%5D');
  insert into public.shuttle_telegram_state (key, value) values ('getUpdates', req::text)
    on conflict (key) do update set value = excluded.value;
  return query select 'Token salvato, gruppo in ricerca'::text,
    'Tra qualche secondo lancia: select * from public.shuttle_telegram_setup();'::text;
end
$$;

-- Ogni minuto il controllo dei «Parti ora».
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'shuttle-telegram';
  perform cron.schedule('shuttle-telegram', '* * * * *', 'select public.shuttle_telegram_tick()');
end
$$;

-- Nessuna di queste funzioni è raggiungibile dall'app o da Internet: solo SQL Editor, trigger e cron.
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.shuttle_telegram_secret(text)', 'public.shuttle_telegram_store(text, text)',
    'public.shuttle_telegram_send(text, text)', 'public.shuttle_telegram_day(date)',
    'public.shuttle_telegram_route(text, text, text)', 'public.shuttle_telegram_room(text)',
    'public.shuttle_telegram_on_ride()', 'public.shuttle_telegram_tick()',
    'public.shuttle_telegram_setup(text, text)']
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end
$$;
