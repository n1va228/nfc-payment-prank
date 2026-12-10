-- NFC CASINO 4.0 — Blackjack server engine
-- Run in Supabase SQL Editor after the base schema and previous game SQL.
-- Rules: 6-deck shoe, dealer stands on all 17s, blackjack pays 3:2.
-- Minimum bet 100; maximum 10,000; bets must be in 100-chip increments.

create table if not exists public.blackjack_sessions (
  id uuid primary key default gen_random_uuid(),
  player_id uuid not null references auth.users(id) on delete cascade,
  bet bigint not null check (bet between 100 and 10000),
  deck jsonb not null,
  player_hand jsonb not null,
  dealer_hand jsonb not null,
  status text not null default 'active' check (status in ('active','finished')),
  created_at timestamptz not null default now(),
  finished_at timestamptz
);

create unique index if not exists blackjack_one_active_session_per_player
  on public.blackjack_sessions(player_id) where status = 'active';

alter table public.blackjack_sessions enable row level security;
drop policy if exists "Players cannot read blackjack sessions directly" on public.blackjack_sessions;
-- No client policies: all access is through SECURITY DEFINER RPCs.

create or replace function public._bj_hand_value(hand jsonb)
returns integer
language plpgsql immutable
set search_path = public
as $$
declare
  total integer := 0;
  aces integer := 0;
  card jsonb;
begin
  for card in select value from jsonb_array_elements(hand) loop
    if card->>'rank' = 'A' then
      total := total + 11; aces := aces + 1;
    else
      total := total + (card->>'value')::integer;
    end if;
  end loop;
  while total > 21 and aces > 0 loop
    total := total - 10; aces := aces - 1;
  end loop;
  return total;
end;
$$;

create or replace function public._bj_draw(deck jsonb)
returns jsonb
language plpgsql
immutable
set search_path = public
as $$
declare
  remaining jsonb;
begin
  if jsonb_array_length(deck) = 0 then
    raise exception 'Колода закончилась. Начни новую игру.';
  end if;
  select coalesce(jsonb_agg(value order by ordinality), '[]'::jsonb)
    into remaining
    from jsonb_array_elements(deck) with ordinality
   where ordinality > 1;
  return jsonb_build_object('card', deck->0, 'deck', remaining);
end;
$$;

create or replace function public.blackjack_action(
  action_name text,
  bet_amount bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  s public.blackjack_sessions%rowtype;
  deck_work jsonb;
  draw_result jsonb;
  p_hand jsonb;
  d_hand jsonb;
  p_score integer;
  d_score integer;
  p_natural boolean;
  d_natural boolean;
  result_status text;
  result_payout bigint := 0;
  result_net bigint := 0;
  new_balance bigint;
  card_ranks text[] := array['A','2','3','4','5','6','7','8','9','10','J','Q','K'];
  card_suits text[] := array['♠','♥','♦','♣'];
  card_rank text;
  card_suit text;
  card_value integer;
  deck_build jsonb;
begin
  if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
  if action_name not in ('start','hit','stand') then raise exception 'Неизвестное действие'; end if;

  if action_name = 'start' then
    if bet_amount is null or bet_amount < 100 or bet_amount > 10000 or bet_amount % 100 <> 0 then
      raise exception 'Ставка должна быть от 100 до 10 000 с шагом 100';
    end if;

    if exists(select 1 from public.blackjack_sessions where player_id=uid and status='active') then
      raise exception 'У тебя уже есть незавершённая раздача';
    end if;

    update public.profiles set balance=balance-bet_amount
     where id=uid and balance>=bet_amount
     returning balance into new_balance;
    if not found then raise exception 'Недостаточно фишек'; end if;

    -- Shuffle six standard 52-card decks on the server.
    select jsonb_agg(card order by random()) into deck_build
    from (
      select jsonb_build_object(
        'rank', rank,
        'suit', suit,
        'value', case when rank='A' then 11 when rank in ('J','Q','K') then 10 else rank::integer end
      ) as card
      from generate_series(1,6) as decks(deck_no) cross join unnest(card_ranks) as ranks(rank) cross join unnest(card_suits) as suits(suit)
    ) shuffled;

    deck_work := deck_build;
    p_hand := '[]'::jsonb; d_hand := '[]'::jsonb;
    for i in 1..4 loop
      draw_result := public._bj_draw(deck_work);
      deck_work := draw_result->'deck';
      if i in (1,3) then p_hand := p_hand || jsonb_build_array(draw_result->'card');
      else d_hand := d_hand || jsonb_build_array(draw_result->'card'); end if;
    end loop;

    p_score := public._bj_hand_value(p_hand);
    d_score := public._bj_hand_value(d_hand);
    p_natural := jsonb_array_length(p_hand)=2 and p_score=21;
    d_natural := jsonb_array_length(d_hand)=2 and d_score=21;

    if p_natural or d_natural then
      if p_natural and d_natural then
        result_status := 'push'; result_payout := bet_amount;
      elsif p_natural then
        result_status := 'blackjack'; result_payout := (bet_amount*5)/2;
      else
        result_status := 'dealer_blackjack'; result_payout := 0;
      end if;
      result_net := result_payout-bet_amount;
      update public.profiles
         set balance=balance+result_payout,
             games=games+1,
             wins=wins+case when result_net>0 then 1 else 0 end,
             losses=losses+case when result_net<=0 then 1 else 0 end,
             net_profit=net_profit+result_net,
             total_wagered=total_wagered+bet_amount,
             total_returned=total_returned+result_payout
       where id=uid returning balance into new_balance;
      insert into public.game_results(player_id,game,bet,payout)
      values(uid,'blackjack',bet_amount,result_payout);
      return jsonb_build_object('status',result_status,'player_hand',p_hand,'dealer_hand',d_hand,
        'player_score',p_score,'dealer_score',d_score,'bet',bet_amount,'payout',result_payout,
        'net_profit',result_net,'balance',new_balance,'finished',true);
    end if;

    insert into public.blackjack_sessions(player_id,bet,deck,player_hand,dealer_hand)
    values(uid,bet_amount,deck_work,p_hand,d_hand);
    return jsonb_build_object('status','active','player_hand',p_hand,'dealer_hand',jsonb_build_array(d_hand->0),
      'dealer_hidden',true,'player_score',p_score,'bet',bet_amount,'balance',new_balance,'finished',false);
  end if;

  select * into s from public.blackjack_sessions
   where player_id=uid and status='active' for update;
  if not found then raise exception 'Нет активной раздачи. Начни новую игру.'; end if;

  deck_work := s.deck; p_hand := s.player_hand; d_hand := s.dealer_hand;

  if action_name = 'hit' then
    draw_result := public._bj_draw(deck_work);
    deck_work := draw_result->'deck';
    p_hand := p_hand || jsonb_build_array(draw_result->'card');
    p_score := public._bj_hand_value(p_hand);

    if p_score > 21 then
      result_status := 'bust'; result_payout := 0; result_net := -s.bet;
      update public.profiles
         set games=games+1, losses=losses+1, net_profit=net_profit+result_net,
             total_wagered=total_wagered+s.bet
       where id=uid returning balance into new_balance;
      update public.blackjack_sessions set player_hand=p_hand,deck=deck_work,status='finished',finished_at=now() where id=s.id;
      insert into public.game_results(player_id,game,bet,payout) values(uid,'blackjack',s.bet,0);
      return jsonb_build_object('status',result_status,'player_hand',p_hand,'dealer_hand',d_hand,
        'player_score',p_score,'dealer_score',public._bj_hand_value(d_hand),'bet',s.bet,
        'payout',0,'net_profit',result_net,'balance',new_balance,'finished',true);
    end if;

    update public.blackjack_sessions set player_hand=p_hand,deck=deck_work where id=s.id;
    return jsonb_build_object('status','active','player_hand',p_hand,'dealer_hand',jsonb_build_array(d_hand->0),
      'dealer_hidden',true,'player_score',p_score,'bet',s.bet,'balance',(select balance from public.profiles where id=uid),'finished',false);
  end if;

  -- Stand: dealer draws until 17 or higher, then settle.
  p_score := public._bj_hand_value(p_hand);
  d_score := public._bj_hand_value(d_hand);
  while d_score < 17 loop
    draw_result := public._bj_draw(deck_work);
    deck_work := draw_result->'deck';
    d_hand := d_hand || jsonb_build_array(draw_result->'card');
    d_score := public._bj_hand_value(d_hand);
  end loop;

  if d_score > 21 or p_score > d_score then
    result_status := 'win'; result_payout := s.bet*2;
  elsif p_score = d_score then
    result_status := 'push'; result_payout := s.bet;
  else
    result_status := 'lose'; result_payout := 0;
  end if;
  result_net := result_payout-s.bet;

  update public.profiles
     set balance=balance+result_payout,
         games=games+1,
         wins=wins+case when result_status='win' then 1 else 0 end,
         losses=losses+case when result_status='lose' then 1 else 0 end,
         net_profit=net_profit+result_net,
         total_wagered=total_wagered+s.bet,
         total_returned=total_returned+result_payout
   where id=uid returning balance into new_balance;

  update public.blackjack_sessions set player_hand=p_hand,dealer_hand=d_hand,deck=deck_work,
    status='finished',finished_at=now() where id=s.id;
  insert into public.game_results(player_id,game,bet,payout) values(uid,'blackjack',s.bet,result_payout);

  return jsonb_build_object('status',result_status,'player_hand',p_hand,'dealer_hand',d_hand,
    'player_score',p_score,'dealer_score',d_score,'bet',s.bet,'payout',result_payout,
    'net_profit',result_net,'balance',new_balance,'finished',true);
end;
$$;

revoke all on function public.blackjack_action(text,bigint) from public, anon;
grant execute on function public.blackjack_action(text,bigint) to authenticated;
revoke all on function public._bj_hand_value(jsonb) from public, anon, authenticated;
revoke all on function public._bj_draw(jsonb) from public, anon, authenticated;
