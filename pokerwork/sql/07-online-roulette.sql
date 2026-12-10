-- NFC CASINO: shared multiplayer European roulette (one bet per player per round).
-- Run AFTER 05-online-rooms.sql. Uses virtual chips only.

create table if not exists public.room_roulette_rounds (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.game_rooms(id) on delete cascade,
  host_id uuid not null references public.profiles(id),
  players_count integer not null check(players_count between 2 and 8),
  status text not null default 'betting' check(status in ('betting','finished')),
  result_number integer check(result_number between 0 and 36),
  result_color text check(result_color in ('red','black','green')),
  created_at timestamptz not null default now(),
  finished_at timestamptz
);

create table if not exists public.room_roulette_bets (
  round_id uuid not null references public.room_roulette_rounds(id) on delete cascade,
  player_id uuid not null references public.profiles(id),
  username text not null,
  bet_amount bigint not null check(bet_amount between 100 and 10000),
  bet_type text not null check(bet_type in ('number','color','parity')),
  bet_choice text not null,
  payout bigint not null default 0 check(payout >= 0),
  created_at timestamptz not null default now(),
  primary key(round_id,player_id),
  check (
    (bet_type='number' and bet_choice ~ '^(0|[1-9]|[12][0-9]|3[0-6])$') or
    (bet_type='color' and bet_choice in ('red','black')) or
    (bet_type='parity' and bet_choice in ('even','odd'))
  )
);

alter table public.room_roulette_rounds enable row level security;
alter table public.room_roulette_bets enable row level security;
revoke all on public.room_roulette_rounds, public.room_roulette_bets from anon, authenticated;
grant select on public.room_roulette_rounds, public.room_roulette_bets to authenticated;
drop policy if exists "Room members read roulette rounds" on public.room_roulette_rounds;
create policy "Room members read roulette rounds" on public.room_roulette_rounds for select to authenticated using(public.is_game_room_member(room_id));
drop policy if exists "Room members read roulette bets" on public.room_roulette_bets;
create policy "Room members read roulette bets" on public.room_roulette_bets for select to authenticated using(
 exists(select 1 from public.room_roulette_rounds rr where rr.id=round_id and public.is_game_room_member(rr.room_id))
);

create or replace function public.start_online_roulette_round(p_room_id uuid)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); r public.game_rooms%rowtype; n integer; rid uuid;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 select * into r from public.game_rooms where id=p_room_id for update;
 if not found then raise exception 'Комната не найдена'; end if;
 if r.game<>'roulette' then raise exception 'Это не комната рулетки'; end if;
 if r.host_id<>uid then raise exception 'Запустить раунд может только хост'; end if;
 if r.status<>'waiting' then raise exception 'Комната уже играет'; end if;
 select count(*) into n from public.game_room_members where room_id=p_room_id;
 if n<2 then raise exception 'Нужно минимум два игрока'; end if;
 insert into public.room_roulette_rounds(room_id,host_id,players_count) values(p_room_id,uid,n) returning id into rid;
 update public.game_rooms set status='playing' where id=p_room_id;
 return jsonb_build_object('round_id',rid,'players_count',n,'status','betting');
end; $$;

create or replace function public.place_online_roulette_bet(p_round_id uuid,p_bet bigint,p_type text,p_choice text)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); rr public.room_roulette_rounds%rowtype; uname text; new_balance bigint;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 if p_bet is null or p_bet not between 100 and 10000 then raise exception 'Ставка должна быть от 100 до 10 000 фишек'; end if;
 if p_type not in ('number','color','parity') then raise exception 'Неверный тип ставки'; end if;
 if p_type='number' and (p_choice !~ '^(0|[1-9]|[12][0-9]|3[0-6])$') then raise exception 'Число должно быть от 0 до 36'; end if;
 if p_type='color' and p_choice not in ('red','black') then raise exception 'Выбери красное или чёрное'; end if;
 if p_type='parity' and p_choice not in ('even','odd') then raise exception 'Выбери чётное или нечётное'; end if;
 select * into rr from public.room_roulette_rounds where id=p_round_id for update;
 if not found or rr.status<>'betting' then raise exception 'Приём ставок закрыт'; end if;
 if not public.is_game_room_member(rr.room_id) then raise exception 'Ты не участник комнаты'; end if;
 if exists(select 1 from public.room_roulette_bets where round_id=p_round_id and player_id=uid) then raise exception 'Ты уже сделал ставку в этом раунде'; end if;
 update public.profiles set balance=balance-p_bet where id=uid and balance>=p_bet returning balance into new_balance;
 if not found then raise exception 'Недостаточно фишек'; end if;
 select username into uname from public.profiles where id=uid;
 insert into public.room_roulette_bets(round_id,player_id,username,bet_amount,bet_type,bet_choice)
 values(p_round_id,uid,uname,p_bet,p_type,p_choice);
 return jsonb_build_object('accepted',true,'balance',new_balance);
end; $$;

create or replace function public.resolve_online_roulette_round(p_round_id uuid)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); rr public.room_roulette_rounds%rowtype; n integer; result_n integer; result_c text; b record; won boolean; mult integer; pay bigint; winners integer:=0;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 select * into rr from public.room_roulette_rounds where id=p_round_id for update;
 if not found then raise exception 'Раунд не найден'; end if;
 if rr.host_id<>uid then raise exception 'Крутить рулетку может только хост'; end if;
 if rr.status<>'betting' then raise exception 'Раунд уже завершён'; end if;
 select count(*) into n from public.room_roulette_bets where round_id=p_round_id;
 if n<>rr.players_count then raise exception 'Ожидаем ставки всех игроков (%/%)', n, rr.players_count; end if;
 result_n:=floor(random()*37)::integer;
 if result_n=0 then result_c:='green';
 elsif result_n in (1,3,5,7,9,12,14,16,18,19,21,23,25,27,30,32,34,36) then result_c:='red';
 else result_c:='black'; end if;
 for b in select * from public.room_roulette_bets where round_id=p_round_id for update loop
   won:=false; mult:=0;
   if b.bet_type='number' and b.bet_choice=result_n::text then won:=true; mult:=36;
   elsif b.bet_type='color' and b.bet_choice=result_c then won:=true; mult:=2;
   elsif b.bet_type='parity' and result_n<>0 and ((b.bet_choice='even' and result_n%2=0) or (b.bet_choice='odd' and result_n%2=1)) then won:=true; mult:=2;
   end if;
   pay:=b.bet_amount*mult;
   update public.room_roulette_bets set payout=pay where round_id=p_round_id and player_id=b.player_id;
   update public.profiles set balance=balance+pay,games=games+1,wins=wins+case when won then 1 else 0 end,losses=losses+case when won then 0 else 1 end,net_profit=net_profit+(pay-b.bet_amount),total_wagered=total_wagered+b.bet_amount,total_returned=total_returned+pay where id=b.player_id;
   insert into public.game_results(player_id,game,bet,payout) values(b.player_id,'roulette',b.bet_amount,pay);
   if won then winners:=winners+1; end if;
 end loop;
 update public.room_roulette_rounds set status='finished',result_number=result_n,result_color=result_c,finished_at=now() where id=p_round_id;
 update public.game_rooms set status='waiting' where id=rr.room_id;
 return jsonb_build_object('number',result_n,'color',result_c,'winners',winners,'status','finished');
end; $$;

revoke all on function public.start_online_roulette_round(uuid) from public,anon;
revoke all on function public.place_online_roulette_bet(uuid,bigint,text,text) from public,anon;
revoke all on function public.resolve_online_roulette_round(uuid) from public,anon;
grant execute on function public.start_online_roulette_round(uuid) to authenticated;
grant execute on function public.place_online_roulette_bet(uuid,bigint,text,text) to authenticated;
grant execute on function public.resolve_online_roulette_round(uuid) to authenticated;

do $$ begin
 if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_roulette_rounds') then alter publication supabase_realtime add table public.room_roulette_rounds; end if;
 if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_roulette_bets') then alter publication supabase_realtime add table public.room_roulette_bets; end if;
end $$;

-- Do not allow a participant to leave while a shared round is active;
-- otherwise the remaining players could be stuck waiting for a missing bet/roll.
create or replace function public.leave_game_room(p_room_id uuid)
returns boolean language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); new_host uuid;
begin
 if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
 if exists(select 1 from public.game_rooms where id=p_room_id and status='playing') then
   raise exception 'Нельзя покинуть комнату во время раунда. Дождитесь завершения.';
 end if;
 delete from public.game_room_members where room_id=p_room_id and player_id=uid;
 if exists(select 1 from public.game_rooms where id=p_room_id and host_id=uid) then
   select player_id into new_host from public.game_room_members where room_id=p_room_id order by joined_at limit 1;
   if new_host is null then delete from public.game_rooms where id=p_room_id;
   else update public.game_rooms set host_id=new_host where id=p_room_id; end if;
 end if;
 return true;
end; $$;
revoke all on function public.leave_game_room(uuid) from public,anon;
grant execute on function public.leave_game_room(uuid) to authenticated;
