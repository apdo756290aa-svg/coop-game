-- شريكان: مخطط الداتابيز (جداول اللعبة فقط، مفيش أي لمس لأي جدول تاني)
-- كل الجداول بتبدأ بـ game_ ومفيهاش أي وصول مباشر: الدوال بس هي اللي بتشتغل.

create table if not exists public.game_rooms (
  code        text primary key,
  host_name   text not null,
  status      text not null default 'waiting',
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '2 hours'
);

create table if not exists public.game_players (
  id         uuid primary key default gen_random_uuid(),
  room_code  text not null references public.game_rooms(code) on delete cascade,
  name       text not null,
  slot       int  not null check (slot between 1 and 8),
  joined_at  timestamptz not null default now(),
  last_seen  timestamptz not null default now(),
  unique (room_code, slot)
);

create index if not exists game_rooms_expires_idx on public.game_rooms (expires_at);
create index if not exists game_players_room_idx on public.game_players (room_code);

alter table public.game_rooms   enable row level security;
alter table public.game_players enable row level security;
revoke all on public.game_rooms   from anon, authenticated;
revoke all on public.game_players from anon, authenticated;

create or replace function public.game_create_room(p_name text)
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_code text;
  v_id   uuid;
  v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  i int; tries int := 0;
begin
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 20 then raise exception 'bad_name'; end if;
  delete from public.game_rooms where expires_at < now();
  if (select count(*) from public.game_rooms) > 800 then raise exception 'too_busy'; end if;
  loop
    tries := tries + 1;
    if tries > 60 then raise exception 'code_error'; end if;
    v_code := '';
    for i in 1..4 loop
      v_code := v_code || substr(v_alpha, 1 + floor(random() * length(v_alpha))::int, 1);
    end loop;
    exit when not exists (select 1 from public.game_rooms r where r.code = v_code);
  end loop;
  insert into public.game_rooms (code, host_name) values (v_code, p_name);
  insert into public.game_players (room_code, name, slot) values (v_code, p_name, 1) returning id into v_id;
  return json_build_object('code', v_code, 'player_id', v_id, 'slot', 1);
end $$;

create or replace function public.game_join_room(p_code text, p_name text)
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_code text := upper(btrim(coalesce(p_code, '')));
  v_room public.game_rooms;
  v_slot int;
  v_id   uuid;
  v_max  int := 8;   -- أقصى عدد لاعبين في الغرفة
begin
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 20 then raise exception 'bad_name'; end if;
  if length(v_code) <> 4 then raise exception 'room_not_found'; end if;
  select * into v_room from public.game_rooms where code = v_code;
  if not found then raise exception 'room_not_found'; end if;
  if v_room.expires_at < now() then raise exception 'room_expired'; end if;
  -- بنفك مكان أي لاعب سايب من غير ما يقفل
  delete from public.game_players where room_code = v_code and last_seen < now() - interval '75 seconds';
  if (select count(*) from public.game_players where room_code = v_code) >= v_max then
    raise exception 'room_full';
  end if;
  select min(s) into v_slot from generate_series(1, v_max) s
   where s not in (select slot from public.game_players where room_code = v_code);
  insert into public.game_players (room_code, name, slot) values (v_code, p_name, v_slot) returning id into v_id;
  update public.game_rooms set status = 'playing' where code = v_code;
  return json_build_object('code', v_code, 'player_id', v_id, 'slot', v_slot, 'max_players', v_max);
end $$;

create or replace function public.game_heartbeat(p_player_id uuid)
returns void language sql security definer set search_path = public, pg_temp as $$
  update public.game_players set last_seen = now() where id = p_player_id;
$$;

create or replace function public.game_leave_room(p_player_id uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_slot int; v_code text; v_left int;
begin
  select slot, room_code into v_slot, v_code from public.game_players where id = p_player_id;
  if v_slot is null then return; end if;
  delete from public.game_players where id = p_player_id;
  if v_slot = 1 then
    delete from public.game_rooms where code = v_code;
  else
    select count(*) into v_left from public.game_players where room_code = v_code;
    update public.game_rooms set status = case when v_left < 2 then 'waiting' else 'playing' end where code = v_code;
  end if;
end $$;

revoke all on function public.game_create_room(text) from public;
revoke all on function public.game_join_room(text, text) from public;
revoke all on function public.game_heartbeat(uuid) from public;
revoke all on function public.game_leave_room(uuid) from public;
grant execute on function public.game_create_room(text) to anon, authenticated;
grant execute on function public.game_join_room(text, text) to anon, authenticated;
grant execute on function public.game_heartbeat(uuid) to anon, authenticated;
grant execute on function public.game_leave_room(uuid) to anon, authenticated;

-- ترقية الجداول اللي اتعملت قبل كده (آمنة ومش بتلمس أي داتا)
alter table public.game_players drop constraint if exists game_players_slot_check;
alter table public.game_players add constraint game_players_slot_check check (slot between 1 and 8);
alter table public.game_rooms drop column if exists guest_name;
