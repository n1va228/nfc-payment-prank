-- NFC CASINO: серверная игра «Кости» для существующих онлайн-комнат.
-- Запускать один раз после rooms-server.sql. Только виртуальные фишки.

create table if not exists public.room_dice_rounds (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.game_rooms(id) on delete cascade,
  host_id uuid not null references public.profiles(id),
  bet bigint not null check (bet between 100 and 5000),
  pot bigint not null check (pot >= 0),
  players_count integer not null check (players_count between 2 and 8),
  status text not null default 'rolling' check (status in ('rolling','finished')),
  winner_ids uuid[] not null default '{}',
  created_at timestamptz not null default now(),
  finished_at timestamptz
);

create table if not exists public.room_dice_rolls (
  round_id uuid not null references public.room_dice_rounds(id) on delete cascade,
  player_id uuid not null references public.profiles(id),
  username text not null,
  die_one smallint not null check (die_one between 1 and 6),
  die_two smallint not null check (die_two between 1 and 6),
  rolled_at timestamptz not null default now(),
  primary key (round_id, player_id)
);

alter table public.room_dice_rounds enable row level security;
alter table public.room_dice_rolls enable row level security;
revoke all on public.room_dice_rounds, public.room_dice_rolls from anon, authenticated;
grant select on public.room_dice_rounds, public.room_dice_rolls to authenticated;

drop policy if exists "Room members read dice rounds" on public.room_dice_rounds;
create policy "Room members read dice rounds" on public.room_dice_rounds
 for select to authenticated using (public.is_game_room_member(room_id));

drop policy if exists "Room members read dice rolls" on public.room_dice_rolls;
create policy "Room members read dice rolls" on public.room_dice_rolls
 for select to authenticated using (
  exists (select 1 from public.room_dice_rounds r where r.id=round_id and public.is_game_room_member(r.room_id))
 );

create or replace function public.start_dice_round(p_room_id uuid, p_bet bigint)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare uid uuid:=auth.uid(); r public.game_rooms%rowtype; n integer; rid uuid; pot_amount bigint;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 if p_bet is null or p_bet not between 100 and 5000 then raise exception 'Ставка должна быть от 100 до 5 000 фишек'; end if;
 select * into r from public.game_rooms where id=p_room_id for update;
 if not found then raise exception 'Комната не найдена'; end if;
 if r.game <> 'dice' then raise exception 'Эта комната не предназначена для игры в кости'; end if;
 if r.host_id <> uid then raise exception 'Начать раунд может только создатель стола'; end if;
 if r.status <> 'waiting' then raise exception 'Комната уже играет'; end if;
 select count(*) into n from public.game_room_members where room_id=p_room_id;
 if n < 2 then raise exception 'Нужно минимум два игрока'; end if;
 if n > r.max_players then raise exception 'Слишком много игроков'; end if;
 -- Списываем ставку у всех участников одной транзакцией. При нехватке средств откатится всё.
 if exists (
   select 1 from public.game_room_members m join public.profiles p on p.id=m.player_id
   where m.room_id=p_room_id and p.balance < p_bet
 ) then raise exception 'У одного или нескольких игроков недостаточно фишек'; end if;
 update public.profiles p set balance=p.balance-p_bet
 where p.id in (select player_id from public.game_room_members where room_id=p_room_id);
 pot_amount := n * p_bet;
 insert into public.room_dice_rounds(room_id,host_id,bet,pot,players_count)
 values(p_room_id,uid,p_bet,pot_amount,n) returning id into rid;
 update public.game_rooms set status='playing' where id=p_room_id;
 return jsonb_build_object('round_id',rid,'bet',p_bet,'pot',pot_amount,'players_count',n,'status','rolling');
end; $$;

create or replace function public.roll_dice(p_round_id uuid)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare uid uuid:=auth.uid(); rr public.room_dice_rounds%rowtype; uname text; d1 integer; d2 integer; total integer; rolled integer; max_total integer; winners uuid[]; winner_count integer; prize bigint; new_bal bigint;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 select * into rr from public.room_dice_rounds where id=p_round_id for update;
 if not found then raise exception 'Раунд не найден'; end if;
 if rr.status <> 'rolling' then raise exception 'Раунд уже завершён'; end if;
 if not public.is_game_room_member(rr.room_id) then raise exception 'Ты не участник этой комнаты'; end if;
 select username into uname from public.profiles where id=uid;
 if exists(select 1 from public.room_dice_rolls where round_id=p_round_id and player_id=uid) then raise exception 'Ты уже бросил кости'; end if;
 -- Случайные значения генерируются на сервере БД, не в браузере.
 d1 := floor(random()*6)::integer+1; d2 := floor(random()*6)::integer+1; total:=d1+d2;
 insert into public.room_dice_rolls(round_id,player_id,username,die_one,die_two)
 values(p_round_id,uid,uname,d1,d2);
 select count(*) into rolled from public.room_dice_rolls where round_id=p_round_id;
 if rolled=rr.players_count then
   select max(die_one+die_two) into max_total from public.room_dice_rolls where round_id=p_round_id;
   select array_agg(player_id) into winners from public.room_dice_rolls where round_id=p_round_id and die_one+die_two=max_total;
   winner_count:=cardinality(winners); prize:=rr.pot / winner_count;
   update public.profiles set balance=balance+prize where id=any(winners);
   update public.room_dice_rounds set status='finished',winner_ids=winners,finished_at=now() where id=p_round_id;
   update public.game_rooms set status='waiting' where id=rr.room_id;
 end if;
 select balance into new_bal from public.profiles where id=uid;
 return jsonb_build_object('die_one',d1,'die_two',d2,'total',total,'rolled',rolled,'players_count',rr.players_count,'finished',rolled=rr.players_count,'balance',new_bal);
end; $$;

revoke all on function public.start_dice_round(uuid,bigint) from public, anon;
revoke all on function public.roll_dice(uuid) from public, anon;
grant execute on function public.start_dice_round(uuid,bigint) to authenticated;
grant execute on function public.roll_dice(uuid) to authenticated;

do $$ begin
 if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_dice_rounds') then alter publication supabase_realtime add table public.room_dice_rounds; end if;
 if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_dice_rolls') then alter publication supabase_realtime add table public.room_dice_rolls; end if;
end $$;
