-- NFC CASINO 4.1 — online rooms and realtime player presence
-- Run once in Supabase SQL Editor AFTER the existing base schema and game migrations.

create table if not exists public.game_rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  game text not null check (game in ('slots','roulette','blackjack','poker','dice')),
  host_id uuid not null references public.profiles(id) on delete cascade,
  is_private boolean not null default true,
  status text not null default 'waiting' check (status in ('waiting','playing','finished')),
  max_players integer not null default 8 check (max_players between 2 and 8),
  created_at timestamptz not null default now()
);

create table if not exists public.game_room_members (
  room_id uuid not null references public.game_rooms(id) on delete cascade,
  player_id uuid not null references public.profiles(id) on delete cascade,
  username text not null,
  joined_at timestamptz not null default now(),
  primary key (room_id, player_id)
);

create index if not exists game_rooms_waiting_idx on public.game_rooms(status, is_private, created_at desc);
create index if not exists game_room_members_player_idx on public.game_room_members(player_id);

alter table public.game_rooms enable row level security;
alter table public.game_room_members enable row level security;
revoke all on public.game_rooms from anon, authenticated;
revoke all on public.game_room_members from anon, authenticated;
grant select on public.game_rooms to authenticated;
grant select on public.game_room_members to authenticated;

create or replace function public.is_game_room_member(p_room_id uuid)
returns boolean language sql stable security definer set search_path = public
as $$ select exists(select 1 from public.game_room_members where room_id=p_room_id and player_id=auth.uid()); $$;
revoke all on function public.is_game_room_member(uuid) from public, anon;
grant execute on function public.is_game_room_member(uuid) to authenticated;

drop policy if exists "Members can view their room or public waiting rooms" on public.game_rooms;
create policy "Members can view their room or public waiting rooms"
 on public.game_rooms for select to authenticated
 using ((is_private = false and status = 'waiting') or public.is_game_room_member(id));

drop policy if exists "Room members can view fellow members" on public.game_room_members;
create policy "Room members can view fellow members"
 on public.game_room_members for select to authenticated
 using (public.is_game_room_member(room_id));

create or replace function public.create_game_room(p_game text, p_private boolean default true)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare uid uuid := auth.uid(); uname text; rid uuid; room_code text; attempt integer := 0;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 if p_game not in ('slots','roulette','blackjack','poker','dice') then raise exception 'Неизвестная игра'; end if;
 select username into uname from public.profiles where id=uid;
 if uname is null then raise exception 'Профиль не найден'; end if;
 loop
   room_code := upper(substr(encode(extensions.gen_random_bytes(6),'hex'),1,6));
   exit when not exists(select 1 from public.game_rooms where code=room_code);
   attempt := attempt+1; if attempt>10 then raise exception 'Не удалось создать код комнаты'; end if;
 end loop;
 insert into public.game_rooms(code,game,host_id,is_private) values(room_code,p_game,uid,coalesce(p_private,true)) returning id into rid;
 insert into public.game_room_members(room_id,player_id,username) values(rid,uid,uname);
 return jsonb_build_object('id',rid,'code',room_code,'game',p_game,'is_private',coalesce(p_private,true),'host_id',uid);
end; $$;

create or replace function public.join_game_room(p_code text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare uid uuid := auth.uid(); uname text; r public.game_rooms%rowtype; member_count integer;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 select username into uname from public.profiles where id=uid;
 select * into r from public.game_rooms where code=upper(trim(p_code)) for update;
 if not found then raise exception 'Комната не найдена'; end if;
 if r.status <> 'waiting' then raise exception 'Игра в этой комнате уже началась'; end if;
 select count(*) into member_count from public.game_room_members where room_id=r.id;
 if member_count >= r.max_players and not exists(select 1 from public.game_room_members where room_id=r.id and player_id=uid) then
   raise exception 'Комната заполнена';
 end if;
 insert into public.game_room_members(room_id,player_id,username) values(r.id,uid,uname)
 on conflict(room_id,player_id) do nothing;
 return jsonb_build_object('id',r.id,'code',r.code,'game',r.game,'is_private',r.is_private,'host_id',r.host_id);
end; $$;

create or replace function public.leave_game_room(p_room_id uuid)
returns boolean language plpgsql security definer set search_path = public
as $$
declare uid uuid := auth.uid(); new_host uuid;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 delete from public.game_room_members where room_id=p_room_id and player_id=uid;
 if exists(select 1 from public.game_rooms where id=p_room_id and host_id=uid) then
   select player_id into new_host from public.game_room_members where room_id=p_room_id order by joined_at limit 1;
   if new_host is null then delete from public.game_rooms where id=p_room_id;
   else update public.game_rooms set host_id=new_host where id=p_room_id; end if;
 end if;
 return true;
end; $$;

create or replace function public.list_public_game_rooms()
returns table(id uuid, code text, game text, host_name text, players integer, max_players integer, created_at timestamptz)
language sql stable security definer set search_path = public
as $$
 select r.id,r.code,r.game,p.username,
        (select count(*)::integer from public.game_room_members m where m.room_id=r.id),
        r.max_players,r.created_at
 from public.game_rooms r join public.profiles p on p.id=r.host_id
 where r.is_private=false and r.status='waiting'
 order by r.created_at desc limit 50;
$$;

revoke all on function public.create_game_room(text,boolean) from public, anon;
revoke all on function public.join_game_room(text) from public, anon;
revoke all on function public.leave_game_room(uuid) from public, anon;
revoke all on function public.list_public_game_rooms() from public, anon;
grant execute on function public.create_game_room(text,boolean) to authenticated;
grant execute on function public.join_game_room(text) to authenticated;
grant execute on function public.leave_game_room(uuid) to authenticated;
grant execute on function public.list_public_game_rooms() to authenticated;

-- Enable realtime updates for the lobby and room participant list.
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='game_rooms') then
    alter publication supabase_realtime add table public.game_rooms;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='game_room_members') then
    alter publication supabase_realtime add table public.game_room_members;
  end if;
end $$;
