-- NFC CASINO: multiplayer blackjack rooms
-- Run AFTER 06-online-dice.sql and 07-online-roulette.sql.
-- One shared dealer, all room members play one hand each. Virtual chips only.

create table if not exists public.room_blackjack_rounds (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.game_rooms(id) on delete cascade,
  host_id uuid not null references public.profiles(id),
  players_count integer not null check (players_count between 2 and 8),
  status text not null default 'playing' check (status in ('playing','finished')),
  deck jsonb not null,
  dealer_hand jsonb not null,
  current_turn uuid,
  created_at timestamptz not null default now(),
  finished_at timestamptz
);

create table if not exists public.room_blackjack_players (
  round_id uuid not null references public.room_blackjack_rounds(id) on delete cascade,
  player_id uuid not null references public.profiles(id),
  username text not null,
  seat_no integer not null,
  bet_amount bigint not null check (bet_amount between 100 and 10000),
  hand jsonb not null,
  player_status text not null default 'active'
    check (player_status in ('active','stood','bust','blackjack','finished')),
  payout bigint not null default 0 check (payout >= 0),
  played_at timestamptz not null default now(),
  primary key (round_id, player_id)
);

alter table public.room_blackjack_rounds enable row level security;
alter table public.room_blackjack_players enable row level security;
revoke all on public.room_blackjack_rounds, public.room_blackjack_players from public, anon, authenticated;
revoke select on public.room_blackjack_rounds, public.room_blackjack_players from anon, authenticated;

drop policy if exists "Room members read blackjack rounds" on public.room_blackjack_rounds;
drop policy if exists "Room members read blackjack players" on public.room_blackjack_players;

create or replace function public._room_bj_score(p_hand jsonb)
returns integer language plpgsql immutable set search_path=public
as $$
declare total integer:=0; aces integer:=0; c jsonb;
begin
  for c in select value from jsonb_array_elements(p_hand) loop
    if c->>'rank'='A' then total:=total+11; aces:=aces+1;
    else total:=total+(c->>'value')::integer; end if;
  end loop;
  while total>21 and aces>0 loop total:=total-10; aces:=aces-1; end loop;
  return total;
end; $$;

create or replace function public._room_bj_draw(p_deck jsonb)
returns jsonb language plpgsql immutable set search_path=public
as $$
declare rest jsonb;
begin
  if jsonb_array_length(p_deck)=0 then raise exception 'Колода закончилась'; end if;
  select coalesce(jsonb_agg(value order by ordinality),'[]'::jsonb)
    into rest from jsonb_array_elements(p_deck) with ordinality where ordinality>1;
  return jsonb_build_object('card',p_deck->0,'deck',rest);
end; $$;

-- Safe state endpoint: each player sees only their own cards until the round ends.
create or replace function public.get_room_blackjack_state(p_room_id uuid)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); r public.room_blackjack_rounds%rowtype;
        players_json jsonb; dealer_visible jsonb;
begin
  if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
  if not public.is_game_room_member(p_room_id) then raise exception 'Ты не участник этой комнаты'; end if;

  select * into r from public.room_blackjack_rounds
    where room_id=p_room_id order by created_at desc limit 1;
  if not found then
    return jsonb_build_object('round',null,'players','[]'::jsonb);
  end if;

  if r.status='finished' then dealer_visible:=r.dealer_hand;
  else dealer_visible:=jsonb_build_array(r.dealer_hand->0); end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'player_id',bp.player_id,
    'username',bp.username,
    'seat_no',bp.seat_no,
    'bet_amount',bp.bet_amount,
    'player_status',bp.player_status,
    'payout',case when r.status='finished' then bp.payout else null end,
    'hand',case when bp.player_id=uid or r.status='finished' then bp.hand else '[]'::jsonb end,
    'score',case when bp.player_id=uid or r.status='finished' then public._room_bj_score(bp.hand) else null end
  ) order by bp.seat_no),'[]'::jsonb)
  into players_json
  from public.room_blackjack_players bp where bp.round_id=r.id;

  return jsonb_build_object(
    'round',jsonb_build_object(
      'id',r.id,'room_id',r.room_id,'status',r.status,
      'current_turn',r.current_turn,'dealer_hand',dealer_visible,
      'finished_at',r.finished_at
    ),
    'players',players_json
  );
end; $$;

revoke all on function public.get_room_blackjack_state(uuid) from public,anon;
grant execute on function public.get_room_blackjack_state(uuid) to authenticated;

create or replace function public._room_bj_finish(p_round_id uuid)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare r public.room_blackjack_rounds%rowtype; dealer jsonb; deck_work jsonb; draw jsonb;
        dealer_score integer; x record; ps integer; natural_dealer boolean; natural_player boolean;
        pay bigint; outcome text; done_count integer:=0; result_list jsonb:='[]'::jsonb;
begin
  select * into r from public.room_blackjack_rounds where id=p_round_id for update;
  if not found or r.status<>'playing' then return jsonb_build_object('finished',true); end if;
  if exists(select 1 from public.room_blackjack_players where round_id=p_round_id and player_status='active') then
    return jsonb_build_object('finished',false,'waiting_for', (select username from public.room_blackjack_players where round_id=p_round_id and player_status='active' order by played_at limit 1));
  end if;
  dealer:=r.dealer_hand; deck_work:=r.deck; dealer_score:=public._room_bj_score(dealer);
  natural_dealer:=jsonb_array_length(dealer)=2 and dealer_score=21;
  if not natural_dealer then
    while dealer_score<17 loop
      draw:=public._room_bj_draw(deck_work); deck_work:=draw->'deck';
      dealer:=dealer||jsonb_build_array(draw->'card');
      dealer_score:=public._room_bj_score(dealer);
    end loop;
  end if;
  for x in select * from public.room_blackjack_players where round_id=p_round_id for update loop
    ps:=public._room_bj_score(x.hand);
    natural_player:=(jsonb_array_length(x.hand)=2 and ps=21);
    if x.player_status='bust' then pay:=0; outcome:='bust';
    elsif natural_player and natural_dealer then pay:=x.bet_amount; outcome:='push';
    elsif natural_player then pay:=(x.bet_amount*5)/2; outcome:='blackjack';
    elsif natural_dealer then pay:=0; outcome:='dealer_blackjack';
    elsif dealer_score>21 or ps>dealer_score then pay:=x.bet_amount*2; outcome:='win';
    elsif ps=dealer_score then pay:=x.bet_amount; outcome:='push';
    else pay:=0; outcome:='lose'; end if;

    update public.room_blackjack_players set payout=pay,player_status='finished'
      where round_id=p_round_id and player_id=x.player_id;
    update public.profiles set
      balance=balance+pay,
      games=games+1,
      wins=wins+case when outcome in ('win','blackjack') then 1 else 0 end,
      losses=losses+case when outcome in ('lose','bust','dealer_blackjack') then 1 else 0 end,
      net_profit=net_profit+(pay-x.bet_amount),
      total_wagered=total_wagered+x.bet_amount,
      total_returned=total_returned+pay
    where id=x.player_id;
    insert into public.game_results(player_id,game,bet,payout)
      values(x.player_id,'blackjack',x.bet_amount,pay);
    result_list:=result_list||jsonb_build_array(jsonb_build_object(
      'player_id',x.player_id,'username',x.username,'status',outcome,
      'player_score',ps,'payout',pay,'net_profit',pay-x.bet_amount));
    done_count:=done_count+1;
  end loop;
  update public.room_blackjack_rounds set status='finished',deck=deck_work,
    dealer_hand=dealer,current_turn=null,finished_at=now() where id=p_round_id;
  update public.game_rooms set status='waiting' where id=r.room_id;
  return jsonb_build_object('finished',true,'dealer_hand',dealer,'dealer_score',dealer_score,'players',result_list);
end; $$;

create or replace function public.start_room_blackjack(p_room_id uuid,p_bet bigint)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); rm public.game_rooms%rowtype; n integer; rid uuid;
        ranks text[]:=array['A','2','3','4','5','6','7','8','9','10','J','Q','K'];
        suits text[]:=array['♠','♥','♦','♣']; deck_build jsonb; deck_work jsonb;
        draw jsonb; dealer jsonb:='[]'::jsonb; v_player_id uuid; v_username text; hand jsonb; sc integer; st text;
        first_turn uuid; seat integer:=0;
begin
  if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
  if p_bet is null or p_bet<100 or p_bet>10000 or p_bet%100<>0 then
    raise exception 'Ставка должна быть от 100 до 10 000 с шагом 100'; end if;
  select * into rm from public.game_rooms where id=p_room_id for update;
  if not found then raise exception 'Комната не найдена'; end if;
  if rm.game<>'blackjack' then raise exception 'Это не комната блэкджека'; end if;
  if rm.host_id<>uid then raise exception 'Начать раздачу может только хост'; end if;
  if rm.status<>'waiting' then raise exception 'Предыдущая раздача ещё не завершена'; end if;
  select count(*) into n from public.game_room_members where room_id=p_room_id;
  if n<2 or n>8 then raise exception 'За столом должно быть от 2 до 8 игроков'; end if;
  if exists(select 1 from public.game_room_members m join public.profiles p on p.id=m.player_id
            where m.room_id=p_room_id and p.balance<p_bet) then
    raise exception 'У одного или нескольких игроков недостаточно фишек'; end if;

  select jsonb_agg(card order by random()) into deck_build from (
    select jsonb_build_object('rank',rank,'suit',suit,
      'value',case when rank='A' then 11 when rank in ('J','Q','K') then 10 else rank::integer end) card
    from generate_series(1,6) d cross join unnest(ranks) r(rank) cross join unnest(suits) s(suit)
  ) shuffled;
  deck_work:=deck_build;
  insert into public.room_blackjack_rounds(room_id,host_id,players_count,deck,dealer_hand)
    values(p_room_id,uid,n,'[]'::jsonb,'[]'::jsonb) returning id into rid;

  for v_player_id,v_username in select gm.player_id,pr.username from public.game_room_members gm
    join public.profiles pr on pr.id=gm.player_id where gm.room_id=p_room_id order by gm.joined_at
  loop
    seat:=seat+1;
    update public.profiles set balance=balance-p_bet where id=v_player_id and balance>=p_bet;
    if not found then raise exception 'Недостаточно фишек у игрока %',v_username; end if;
    hand:='[]'::jsonb;
    for i in 1..2 loop
      draw:=public._room_bj_draw(deck_work); deck_work:=draw->'deck';
      hand:=hand||jsonb_build_array(draw->'card');
    end loop;
    sc:=public._room_bj_score(hand);
    st:=case when sc=21 then 'blackjack' else 'active' end;
    insert into public.room_blackjack_players(round_id,player_id,username,seat_no,bet_amount,hand,player_status)
      values(rid,v_player_id,v_username,seat,p_bet,hand,st);
    if st='active' and first_turn is null then first_turn:=v_player_id; end if;
  end loop;
  for i in 1..2 loop
    draw:=public._room_bj_draw(deck_work); deck_work:=draw->'deck';
    dealer:=dealer||jsonb_build_array(draw->'card');
  end loop;
  update public.room_blackjack_rounds set deck=deck_work,dealer_hand=dealer,current_turn=first_turn where id=rid;
  update public.game_rooms set status='playing' where id=p_room_id;
  if first_turn is null then return public._room_bj_finish(rid)||jsonb_build_object('round_id',rid); end if;
  return jsonb_build_object('round_id',rid,'status','playing','players_count',n,'current_turn',first_turn);
end; $$;

create or replace function public.room_blackjack_action(p_round_id uuid,p_action text)
returns jsonb language plpgsql security definer set search_path=public
as $$
declare uid uuid:=auth.uid(); r public.room_blackjack_rounds%rowtype; pl public.room_blackjack_players%rowtype;
        deck_work jsonb; v_hand jsonb; draw jsonb; sc integer; next_id uuid; next_status text;
        finish_result jsonb; dealer jsonb; result_players jsonb;
begin
  if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
  if p_action not in ('hit','stand') then raise exception 'Неизвестное действие'; end if;
  select * into r from public.room_blackjack_rounds where id=p_round_id for update;
  if not found or r.status<>'playing' then raise exception 'Раздача не активна'; end if;
  if not public.is_game_room_member(r.room_id) then raise exception 'Ты не участник комнаты'; end if;
  if r.current_turn<>uid then raise exception 'Сейчас ход другого игрока'; end if;
  select * into pl from public.room_blackjack_players where round_id=p_round_id and player_id=uid for update;
  if not found or pl.player_status<>'active' then raise exception 'У тебя нет активного хода'; end if;
  v_hand:=pl.hand; deck_work:=r.deck;
  if p_action='hit' then
    draw:=public._room_bj_draw(deck_work); deck_work:=draw->'deck';
    v_hand:=v_hand||jsonb_build_array(draw->'card');
    sc:=public._room_bj_score(v_hand);
    update public.room_blackjack_players set hand=v_hand,player_status=case when sc>21 then 'bust' else 'active' end
      where round_id=p_round_id and player_id=uid;
    update public.room_blackjack_rounds set deck=deck_work where id=p_round_id;
    if sc<=21 then
      return jsonb_build_object('action','hit','player_score',sc,'busted',false);
    end if;
  else
    sc:=public._room_bj_score(v_hand);
    update public.room_blackjack_players set player_status='stood' where round_id=p_round_id and player_id=uid;
  end if;

  select player_id into next_id from public.room_blackjack_players
    where round_id=p_round_id and player_status='active'
      and seat_no>(select seat_no from public.room_blackjack_players where round_id=p_round_id and player_id=uid) order by seat_no limit 1;
  if next_id is null then
    select player_id into next_id from public.room_blackjack_players
      where round_id=p_round_id and player_status='active' and player_id<>uid
      order by seat_no limit 1;
  end if;
  update public.room_blackjack_rounds set current_turn=next_id where id=p_round_id;
  if next_id is null then
    finish_result:=public._room_bj_finish(p_round_id);
    return jsonb_build_object('action',p_action,'busted',(p_action='hit'),'finished',true,'result',finish_result);
  end if;
  return jsonb_build_object('action',p_action,'busted',(p_action='hit'),'finished',false,'next_turn',next_id);
end; $$;

revoke all on function public._room_bj_score(jsonb) from public,anon,authenticated;
revoke all on function public._room_bj_draw(jsonb) from public,anon,authenticated;
revoke all on function public._room_bj_finish(uuid) from public,anon,authenticated;
revoke all on function public.start_room_blackjack(uuid,bigint) from public,anon;
revoke all on function public.room_blackjack_action(uuid,text) from public,anon;
grant execute on function public.start_room_blackjack(uuid,bigint) to authenticated;
grant execute on function public.room_blackjack_action(uuid,text) to authenticated;

do $$ begin
  if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_blackjack_rounds') then
    alter publication supabase_realtime add table public.room_blackjack_rounds;
  end if;
  if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_blackjack_players') then
    alter publication supabase_realtime add table public.room_blackjack_players;
  end if;
end $$;
