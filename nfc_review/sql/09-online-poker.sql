-- NFC CASINO Online Texas Hold'em v1
-- Fixed-limit MVP: 2-6 players, blinds 100/200, one raise per street, no side pots/all-ins.
create table if not exists public.room_poker_rounds(
 id uuid primary key default gen_random_uuid(),
 room_id uuid not null references public.game_rooms(id) on delete cascade,
 status text not null default 'playing' check(status in ('playing','finished')),
 street text not null default 'preflop' check(street in ('preflop','flop','turn','river','showdown')),
 deck jsonb not null,
 board jsonb not null default '[]'::jsonb,
 pot bigint not null default 0,
 current_bet bigint not null default 200,
 current_turn uuid,
 dealer_seat integer not null,
 players_count integer not null,
 raise_count integer not null default 0 check(raise_count between 0 and 1),
 created_at timestamptz not null default now(),
 finished_at timestamptz
);
create table if not exists public.room_poker_players(
 round_id uuid not null references public.room_poker_rounds(id) on delete cascade,
 player_id uuid not null references public.profiles(id),
 username text not null,
 seat_no integer not null,
 hole_cards jsonb not null,
 stack bigint not null,
 bet_street bigint not null default 0,
 total_bet bigint not null default 0,
 player_status text not null default 'active' check(player_status in ('active','folded','winner','lost')),
 acted boolean not null default false,
 payout bigint not null default 0,
 primary key(round_id,player_id)
);
alter table public.room_poker_rounds add column if not exists raise_count integer not null default 0;
alter table public.room_poker_rounds enable row level security;
alter table public.room_poker_players enable row level security;
revoke all on public.room_poker_rounds,public.room_poker_players from public,anon,authenticated;
drop policy if exists "poker rounds member read" on public.room_poker_rounds;
drop policy if exists "poker players member read" on public.room_poker_players;
create or replace function public._poker_eval5(cards jsonb)
returns bigint language plpgsql immutable set search_path=public
as $$
declare
 ranks int[]; suits text[]; distinct_r int[]; group_ranks int[]; group_counts int[];
 kick int[]:=array[]::int[]; straight int:=0; cat int:=0; flush boolean:=false;
 i int; v bigint:=0;
begin
 if jsonb_array_length(cards)<>5 then raise exception 'Нужно ровно пять карт'; end if;
 select array_agg((x->>'rank')::int order by (x->>'rank')::int desc),
        array_agg(x->>'suit')
 into ranks,suits from jsonb_array_elements(cards) x;
 flush:=suits[1]=suits[2] and suits[2]=suits[3] and suits[3]=suits[4] and suits[4]=suits[5];
 select array_agg(q order by q desc) into distinct_r from (select distinct unnest(ranks) q) d;
 select array_agg(rank order by n desc,rank desc),array_agg(n order by n desc,rank desc)
 into group_ranks,group_counts
 from (select rr as rank,count(*)::int as n from unnest(ranks) rr group by rr) g;
 if cardinality(distinct_r)=5 then
  if distinct_r[1]-distinct_r[5]=4 then straight:=distinct_r[1];
  elsif distinct_r=array[14,5,4,3,2] then straight:=5; end if;
 end if;
 if flush and straight>0 then
  cat:=8; kick:=array[straight];
 elsif group_counts[1]=4 then
  cat:=7; kick:=array[group_ranks[1],group_ranks[2]];
 elsif group_counts[1]=3 and group_counts[2]=2 then
  cat:=6; kick:=array[group_ranks[1],group_ranks[2]];
 elsif flush then
  cat:=5; kick:=ranks;
 elsif straight>0 then
  cat:=4; kick:=array[straight];
 elsif group_counts[1]=3 then
  cat:=3; kick:=group_ranks;
 elsif group_counts[1]=2 and group_counts[2]=2 then
  cat:=2; kick:=group_ranks;
 elsif group_counts[1]=2 then
  cat:=1; kick:=group_ranks;
 else
  cat:=0; kick:=ranks;
 end if;
 -- Код сравнения: категория, затем пять кикеров в системе счисления с основанием 15.
 v:=cat;
 for i in 1..5 loop v:=v*15+coalesce(kick[i],0); end loop;
 return v;
end; $$;

create or replace function public._poker_eval7(cards jsonb)
returns bigint language plpgsql immutable set search_path=public
as $$
declare i int;j int;k int;l int;m int; best bigint:=0; hand jsonb;
begin
 if jsonb_array_length(cards)<>7 then raise exception 'Для оценки нужны семь карт'; end if;
 for i in 0..2 loop for j in i+1..3 loop for k in j+1..4 loop
 for l in k+1..5 loop for m in l+1..6 loop
 hand=jsonb_build_array(cards->i,cards->j,cards->k,cards->l,cards->m);
 best:=greatest(best,public._poker_eval5(hand));
 end loop;end loop;end loop;end loop;end loop;
 return best;
end; $$;

create or replace function public.get_room_poker_state(p_room_id uuid)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); r public.room_poker_rounds%rowtype; ps jsonb;
begin
 if uid is null or not public.is_game_room_member(p_room_id) then raise exception 'Нет доступа к комнате'; end if;
 select * into r from public.room_poker_rounds where room_id=p_room_id order by created_at desc limit 1;
 if not found then return jsonb_build_object('round',null,'players','[]'::jsonb); end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'player_id',p.player_id,'username',p.username,'seat_no',p.seat_no,'stack',p.stack,
  'bet_street',p.bet_street,'total_bet',p.total_bet,'player_status',p.player_status,
  'acted',p.acted,'payout',case when r.status='finished' then p.payout else null end,
  'hole_cards',case when p.player_id=uid or r.status='finished' then p.hole_cards else '[]'::jsonb end
 ) order by p.seat_no),'[]'::jsonb) into ps
 from public.room_poker_players p where p.round_id=r.id;
 return jsonb_build_object('round',jsonb_build_object('id',r.id,'status',r.status,'street',r.street,'board',r.board,'pot',r.pot,'current_bet',r.current_bet,'current_turn',r.current_turn,'dealer_seat',r.dealer_seat,'raise_count',r.raise_count),'players',ps);
end; $$;

create or replace function public.start_room_poker(p_room_id uuid,p_buyin bigint default 10000)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); rm public.game_rooms%rowtype; n int; rid uuid; deck jsonb; hole jsonb; v record; seat int:=0; sb uuid; bb uuid; pot bigint:=0; first_turn uuid;
 ranks int[]:=array[2,3,4,5,6,7,8,9,10,11,12,13,14]; suits text[]:=array['♠','♥','♦','♣']; d jsonb;
begin
 if uid is null then raise exception 'Войди в аккаунт'; end if;
 select * into rm from public.game_rooms where id=p_room_id for update;
 if not found or rm.game<>'poker' then raise exception 'Это не покерная комната'; end if;
 if rm.host_id<>uid then raise exception 'Раздачу запускает хост'; end if;
 if rm.status<>'waiting' then raise exception 'Предыдущая раздача не завершена'; end if;
 select count(*) into n from public.game_room_members where room_id=p_room_id;
 if n<2 or n>6 then raise exception 'Для покера нужно от 2 до 6 игроков'; end if;
 if p_buyin<2000 or p_buyin>50000 or p_buyin%100<>0 then raise exception 'Бай-ин: 2 000–50 000, кратно 100'; end if;
 if exists(select 1 from public.game_room_members m join public.profiles p on p.id=m.player_id where m.room_id=p_room_id and p.balance<p_buyin) then raise exception 'У игрока недостаточно фишек для бай-ина'; end if;
 select jsonb_agg(card order by random()) into deck from (
  select jsonb_build_object('rank',rank,'suit',suit,'label',case when rank=14 then 'A' when rank=13 then 'K' when rank=12 then 'Q' when rank=11 then 'J' else rank::text end)
  card from unnest(ranks) rank cross join unnest(suits) suit
 ) x;
 insert into public.room_poker_rounds(room_id,deck,board,pot,current_bet,dealer_seat,players_count)
 values(p_room_id,deck,'[]',0,200,1,n) returning id into rid;
 for v in select gm.player_id,pr.username from public.game_room_members gm join public.profiles pr on pr.id=gm.player_id where gm.room_id=p_room_id order by gm.joined_at loop
  seat:=seat+1; hole:=jsonb_build_array(deck->((seat-1)*2),deck->((seat-1)*2+1));
  update public.profiles set balance=balance-p_buyin where id=v.player_id;
  insert into public.room_poker_players(round_id,player_id,username,seat_no,hole_cards,stack)
  values(rid,v.player_id,v.username,seat,hole,p_buyin);
 end loop;
 select player_id into sb from public.room_poker_players where round_id=rid and seat_no=1;
 select player_id into bb from public.room_poker_players where round_id=rid and seat_no=2;
 update public.room_poker_players set stack=stack-100,bet_street=100,total_bet=100 where round_id=rid and player_id=sb;
 update public.room_poker_players set stack=stack-200,bet_street=200,total_bet=200 where round_id=rid and player_id=bb;
 update public.room_poker_rounds set pot=300,current_turn=(select player_id from public.room_poker_players where round_id=rid and seat_no=1) where id=rid;
 update public.game_rooms set status='playing' where id=p_room_id;
 return jsonb_build_object('round_id',rid,'status','playing','players',n);
end; $$;

create or replace function public.room_poker_action(p_round_id uuid,p_action text)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); r public.room_poker_rounds%rowtype; me public.room_poker_players%rowtype;
 v_next uuid; v_need bigint; v_pay bigint:=0; v_active int; v_unacted int; v_board jsonb; v_deck jsonb; v_street text; v_pot bigint;
 v_winner uuid; v_best bigint:=-1; v_score bigint; v_cards jsonb; v_p record; v_winners uuid[]:='{}'; v_share bigint;
begin
 if uid is null then raise exception 'Войди в аккаунт'; end if;
 select * into r from public.room_poker_rounds where id=p_round_id for update;
 if not found or r.status<>'playing' then raise exception 'Раздача не активна'; end if;
 if r.current_turn<>uid then raise exception 'Сейчас ход другого игрока'; end if;
 select * into me from public.room_poker_players where round_id=p_round_id and player_id=uid for update;
 if me.player_status<>'active' then raise exception 'Ты не можешь ходить'; end if;
 v_need:=greatest(0,r.current_bet-me.bet_street);
 if p_action='fold' then
  update public.room_poker_players set player_status='folded',acted=true where round_id=p_round_id and player_id=uid;
 elsif p_action='check' then
  if v_need>0 then raise exception 'Нужно уравнять ставку или сбросить карты'; end if;
  update public.room_poker_players set acted=true where round_id=p_round_id and player_id=uid;
 elsif p_action='call' then
  if v_need=0 then raise exception 'Нечего уравнивать — используй чек'; end if;
  if me.stack<=v_need then raise exception 'Нужен запас фишек сверх колла; короткие стеки пока не поддерживаются'; end if;
  update public.room_poker_players set stack=stack-v_need,bet_street=bet_street+v_need,total_bet=total_bet+v_need,acted=true where round_id=p_round_id and player_id=uid;
  update public.room_poker_rounds set pot=pot+v_need where id=p_round_id;
 elsif p_action='raise' then
  if r.raise_count>=1 then raise exception 'На этой улице рейз уже был'; end if;
  if me.stack<=v_need+200 then raise exception 'Нужен запас фишек сверх рейза; короткие стеки пока не поддерживаются'; end if;
  v_pay:=v_need+200;
  update public.room_poker_players set stack=stack-v_pay,bet_street=bet_street+v_pay,total_bet=total_bet+v_pay,acted=true where round_id=p_round_id and player_id=uid;
  update public.room_poker_rounds set pot=pot+v_pay,current_bet=current_bet+200,raise_count=raise_count+1 where id=p_round_id;
  update public.room_poker_players set acted=false where round_id=p_round_id and player_id<>uid and player_status='active';
 else raise exception 'Неизвестное действие'; end if;

 select count(*) into v_active from public.room_poker_players where round_id=p_round_id and player_status='active';
 if v_active=1 then
  select player_id into v_winner from public.room_poker_players where round_id=p_round_id and player_status='active';
  select pot into v_pot from public.room_poker_rounds where id=p_round_id;
  update public.profiles set balance=balance+v_pot+(select stack from public.room_poker_players where round_id=p_round_id and player_id=v_winner) where id=v_winner;
  update public.profiles p set balance=p.balance+rp.stack from public.room_poker_players rp where rp.round_id=p_round_id and rp.player_id<>v_winner;
  update public.room_poker_players set player_status=case when player_id=v_winner then 'winner' else player_status end,payout=case when player_id=v_winner then v_pot else 0 end where round_id=p_round_id;
  update public.room_poker_rounds set status='finished',street='showdown',current_turn=null,finished_at=now() where id=p_round_id;
  update public.game_rooms set status='waiting' where id=r.room_id;
  return jsonb_build_object('finished',true,'winner',v_winner,'payout',v_pot);
 end if;

 select count(*) into v_unacted from public.room_poker_players where round_id=p_round_id and player_status='active' and (not acted or bet_street<r.current_bet);
 if v_unacted=0 then
  v_board:=r.board;v_deck:=r.deck;v_street:=r.street;
  if v_street='preflop' then
   v_board:=jsonb_build_array(v_deck->12,v_deck->13,v_deck->14);v_street:='flop';
  elsif v_street='flop' then v_board:=v_board||jsonb_build_array(v_deck->15);v_street:='turn';
  elsif v_street='turn' then v_board:=v_board||jsonb_build_array(v_deck->16);v_street:='river';
  else
   for v_p in select * from public.room_poker_players where round_id=p_round_id and player_status='active' loop
    v_cards:=v_p.hole_cards||v_board;v_score:=public._poker_eval7(v_cards);
    if v_score>v_best then v_best:=v_score;v_winners:=array[v_p.player_id];elsif v_score=v_best then v_winners:=array_append(v_winners,v_p.player_id);end if;
   end loop;
   select pot into v_pot from public.room_poker_rounds where id=p_round_id;
   v_share:=v_pot/cardinality(v_winners);
   update public.profiles p set balance=p.balance+rp.stack from public.room_poker_players rp where rp.round_id=p_round_id;
   foreach v_winner in array v_winners loop
    update public.profiles set balance=balance+v_share where id=v_winner;
    update public.room_poker_players set player_status='winner',payout=v_share where round_id=p_round_id and player_id=v_winner;
   end loop;
   update public.room_poker_players set player_status='lost' where round_id=p_round_id and player_status='active';
   update public.room_poker_rounds set status='finished',street='showdown',current_turn=null,finished_at=now() where id=p_round_id;
   update public.game_rooms set status='waiting' where id=r.room_id;
   return jsonb_build_object('finished',true,'winners',to_jsonb(v_winners),'payout_each',v_share);
  end if;
  update public.room_poker_players set bet_street=0,acted=false where round_id=p_round_id and player_status='active';
  update public.room_poker_rounds set street=v_street,board=v_board,deck=v_deck,current_bet=0,raise_count=0 where id=p_round_id;
 end if;
 select player_id into v_next from public.room_poker_players where round_id=p_round_id and player_status='active' and not acted order by seat_no limit 1;
 if v_next is null then select player_id into v_next from public.room_poker_players where round_id=p_round_id and player_status='active' order by seat_no limit 1; end if;
 update public.room_poker_rounds set current_turn=v_next where id=p_round_id;
 return jsonb_build_object('finished',false,'next_turn',v_next);
end; $$;

revoke all on public.room_poker_rounds,public.room_poker_players from public,anon,authenticated;
drop policy if exists "poker rounds member read" on public.room_poker_rounds;
drop policy if exists "poker players member read" on public.room_poker_players;
revoke all on function public._poker_eval5(jsonb),public._poker_eval7(jsonb) from public,anon,authenticated;
revoke all on function public.get_room_poker_state(uuid),public.start_room_poker(uuid,bigint),public.room_poker_action(uuid,text) from public,anon;
grant execute on function public.get_room_poker_state(uuid),public.start_room_poker(uuid,bigint),public.room_poker_action(uuid,text) to authenticated;
do $$ begin
 if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_poker_rounds') then alter publication supabase_realtime add table public.room_poker_rounds; end if;
 if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_poker_players') then alter publication supabase_realtime add table public.room_poker_players; end if;
end $$;
