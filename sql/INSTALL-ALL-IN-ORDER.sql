-- NFC CASINO consolidated SQL installer. Run ONLY in a fresh Supabase project.


-- ===== 01-base-schema.sql =====

-- NFC CASINO 3.0 — Supabase SQL
-- Выполни целиком в Supabase → SQL Editor → New query → Run.
-- Перед регистрацией отключи Authentication → Providers → Email → Confirm email.

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique,
  balance bigint not null default 10000 check (balance >= 0),
  wins integer not null default 0,
  losses integer not null default 0,
  games integer not null default 0,
  net_profit bigint not null default 0,
  total_wagered bigint not null default 0,
  total_returned bigint not null default 0,
  created_at timestamptz not null default now(),
  constraint username_format check (username ~ '^[A-Za-z0-9_]{3,16}$')
);

create table if not exists public.game_results (
  id bigint generated always as identity primary key,
  player_id uuid not null references public.profiles(id) on delete cascade,
  game text not null check (game in ('slots','roulette','blackjack')),
  bet bigint not null check (bet >= 100),
  payout bigint not null check (payout >= 0),
  net_profit bigint generated always as (payout - bet) stored,
  created_at timestamptz not null default now()
);

create table if not exists public.daily_bonus_claims (
  player_id uuid not null references public.profiles(id) on delete cascade,
  claim_date date not null default current_date,
  primary key(player_id, claim_date)
);

create index if not exists game_results_player_game_idx on public.game_results(player_id, game);
create index if not exists game_results_created_idx on public.game_results(created_at desc);

-- Создание профиля автоматически после регистрации через Supabase Auth.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
declare uname text;
begin
  uname := coalesce(new.raw_user_meta_data->>'username','');
  if uname !~ '^[A-Za-z0-9_]{3,16}$' then
    raise exception 'Invalid nickname';
  end if;
  insert into public.profiles(id, username) values(new.id, uname);
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
for each row execute procedure public.handle_new_user();

-- Публичные таблицы рейтинга. Общий рейтинг — суммарный чистый результат.
create or replace view public.leaderboard_all
with (security_invoker = true) as
select username, net_profit as score, wins, games
from public.profiles;

create or replace view public.leaderboard_games
with (security_invoker = true) as
select p.username, g.game, sum(g.net_profit)::bigint as score,
       count(*) filter (where g.net_profit > 0)::integer as wins,
       count(*)::integer as games
from public.game_results g
join public.profiles p on p.id = g.player_id
group by p.username, g.game;

-- Бонус строго один раз в календарный день на аккаунт.
create or replace function public.claim_daily_bonus()
returns bigint language plpgsql security definer set search_path = public
as $$
declare uid uuid := auth.uid(); new_balance bigint;
begin
  if uid is null then raise exception 'Нужно войти в аккаунт'; end if;
  insert into public.daily_bonus_claims(player_id, claim_date)
  values(uid, current_date) on conflict do nothing;
  if not found then raise exception 'Сегодняшний бонус уже получен'; end if;
  update public.profiles set balance = balance + 1000 where id = uid
  returning balance into new_balance;
  return new_balance;
end;
$$;

alter table public.profiles enable row level security;
alter table public.game_results enable row level security;
alter table public.daily_bonus_claims enable row level security;

drop policy if exists "Profiles visible to club" on public.profiles;
create policy "Profiles visible to club" on public.profiles for select to authenticated using (true);

drop policy if exists "Game results visible to club" on public.game_results;
create policy "Game results visible to club" on public.game_results for select to authenticated using (true);

-- Игрокам нельзя напрямую менять баланс, статистику или результаты.
revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
revoke all on public.game_results from anon, authenticated;
grant select on public.game_results to authenticated;
revoke all on public.daily_bonus_claims from anon, authenticated;

grant select on public.leaderboard_all to authenticated;
grant select on public.leaderboard_games to authenticated;
grant execute on function public.claim_daily_bonus() to authenticated;

-- Важно: пока игровые RPC не добавлены, записи результатов и списание ставок
-- закрыты. Не открывай INSERT/UPDATE для клиентов — это позволит подделывать рейтинг.



-- ===== 02-slots-server.sql =====

-- NFC CASINO 3.0 — server-side Slots game
-- Run this in Supabase SQL Editor AFTER the base SQL and admin migration.

create or replace function public.play_slots(bet_amount bigint)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  current_balance bigint;
  final_symbols text[];
  symbol_a text;
  symbol_b text;
  symbol_c text;
  multiplier integer := 0;
  payout_amount bigint := 0;
  new_balance bigint;
  net_amount bigint;
begin
  if uid is null then
    raise exception 'Сначала войди в аккаунт';
  end if;

  if bet_amount is null or bet_amount < 100 or bet_amount > 5000 then
    raise exception 'Ставка должна быть от 100 до 5 000 фишек';
  end if;

  -- Atomic debit: simultaneous requests cannot spend the same balance twice.
  update public.profiles
     set balance = balance - bet_amount
   where id = uid and balance >= bet_amount
   returning balance into current_balance;

  if not found then
    raise exception 'Недостаточно фишек';
  end if;

  -- Random outcome is generated on the database server, not in the browser.
  -- Equal-weight symbol draw for this first playable version.
  final_symbols := array[
    (array['🍒','🍋','🔔','⭐','💎','7️⃣'])[floor(random()*6)::integer + 1],
    (array['🍒','🍋','🔔','⭐','💎','7️⃣'])[floor(random()*6)::integer + 1],
    (array['🍒','🍋','🔔','⭐','💎','7️⃣'])[floor(random()*6)::integer + 1]
  ];

  symbol_a := final_symbols[1];
  symbol_b := final_symbols[2];
  symbol_c := final_symbols[3];

  if symbol_a = symbol_b and symbol_b = symbol_c then
    multiplier := case symbol_a
      when '💎' then 10
      when '⭐' then 7
      else 5
    end;
  elsif symbol_a = symbol_b or symbol_a = symbol_c or symbol_b = symbol_c then
    multiplier := 2;
  else
    multiplier := 0;
  end if;

  payout_amount := bet_amount * multiplier;
  net_amount := payout_amount - bet_amount;

  update public.profiles
     set balance = balance + payout_amount,
         games = games + 1,
         wins = wins + case when net_amount > 0 then 1 else 0 end,
         losses = losses + case when net_amount <= 0 then 1 else 0 end,
         net_profit = net_profit + net_amount,
         total_wagered = total_wagered + bet_amount,
         total_returned = total_returned + payout_amount
   where id = uid
   returning balance into new_balance;

  insert into public.game_results(player_id, game, bet, payout)
  values(uid, 'slots', bet_amount, payout_amount);

  return jsonb_build_object(
    'symbols', to_jsonb(final_symbols),
    'multiplier', multiplier,
    'bet', bet_amount,
    'payout', payout_amount,
    'net_profit', net_amount,
    'balance', new_balance
  );
end;
$$;

revoke all on function public.play_slots(bigint) from public, anon;
grant execute on function public.play_slots(bigint) to authenticated;



-- ===== 03-roulette-server.sql =====

-- NFC CASINO 4.0 — European Roulette
-- Run in Supabase SQL Editor AFTER the existing base SQL and slots-server.sql.
-- One bet per spin: straight number (36x total return), red/black or even/odd (2x total return).

create or replace function public.play_roulette(
  bet_amount bigint,
  bet_type text,
  bet_choice text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  current_balance bigint;
  new_balance bigint;
  result_number integer;
  result_color text;
  won boolean := false;
  multiplier integer := 0;
  payout_amount bigint := 0;
  net_amount bigint;
  choice_number integer;
begin
  if uid is null then
    raise exception 'Сначала войди в аккаунт';
  end if;

  if bet_amount is null or bet_amount < 100 or bet_amount > 10000 then
    raise exception 'Ставка должна быть от 100 до 10 000 фишек';
  end if;

  if bet_type not in ('number','color','parity') then
    raise exception 'Неизвестный тип ставки';
  end if;

  if bet_type = 'number' then
    if bet_choice !~ '^(0|[1-9]|[12][0-9]|3[0-6])$' then
      raise exception 'Выбери число от 0 до 36';
    end if;
    choice_number := bet_choice::integer;
  elsif bet_type = 'color' then
    if bet_choice not in ('red','black') then
      raise exception 'Выбери красное или чёрное';
    end if;
  elsif bet_type = 'parity' then
    if bet_choice not in ('even','odd') then
      raise exception 'Выбери чётное или нечётное';
    end if;
  end if;

  -- Atomic debit.
  update public.profiles
     set balance = balance - bet_amount
   where id = uid and balance >= bet_amount
   returning balance into current_balance;

  if not found then
    raise exception 'Недостаточно фишек';
  end if;

  -- European wheel: 0–36, single zero.
  result_number := floor(random() * 37)::integer;
  if result_number = 0 then
    result_color := 'green';
  elsif result_number in (1,3,5,7,9,12,14,16,18,19,21,23,25,27,30,32,34,36) then
    result_color := 'red';
  else
    result_color := 'black';
  end if;

  if bet_type = 'number' then
    won := result_number = choice_number;
    if won then multiplier := 36; end if;
  elsif bet_type = 'color' then
    won := result_color = bet_choice;
    if won then multiplier := 2; end if;
  elsif bet_type = 'parity' then
    won := result_number <> 0 and
      ((bet_choice = 'even' and result_number % 2 = 0) or
       (bet_choice = 'odd' and result_number % 2 = 1));
    if won then multiplier := 2; end if;
  end if;

  payout_amount := bet_amount * multiplier;
  net_amount := payout_amount - bet_amount;

  update public.profiles
     set balance = balance + payout_amount,
         games = games + 1,
         wins = wins + case when net_amount > 0 then 1 else 0 end,
         losses = losses + case when net_amount <= 0 then 1 else 0 end,
         net_profit = net_profit + net_amount,
         total_wagered = total_wagered + bet_amount,
         total_returned = total_returned + payout_amount
   where id = uid
   returning balance into new_balance;

  insert into public.game_results(player_id, game, bet, payout)
  values(uid, 'roulette', bet_amount, payout_amount);

  return jsonb_build_object(
    'number', result_number,
    'color', result_color,
    'won', won,
    'bet_type', bet_type,
    'bet_choice', bet_choice,
    'bet', bet_amount,
    'multiplier', multiplier,
    'payout', payout_amount,
    'net_profit', net_amount,
    'balance', new_balance
  );
end;
$$;

revoke all on function public.play_roulette(bigint,text,text) from public, anon;
grant execute on function public.play_roulette(bigint,text,text) to authenticated;



-- ===== 04-blackjack-server.sql =====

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



-- ===== 05-online-rooms.sql =====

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



-- ===== 06-online-dice.sql =====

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



-- ===== 07-online-roulette.sql =====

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



-- ===== 08-online-blackjack.sql =====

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



-- ===== 09-online-poker.sql =====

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



-- ===== 10-poker-rules-fix.sql =====

-- NFC CASINO: исправление сравнения покерных комбинаций и ограничения рейза.
-- Для уже установленного проекта: выполнить ОДИН РАЗ после sql/09-online-poker.sql.
-- Безопасно повторно: колонка добавляется через IF NOT EXISTS, функции заменяются.

alter table public.room_poker_rounds
 add column if not exists raise_count integer not null default 0;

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

revoke all on function public._poker_eval5(jsonb) from public,anon,authenticated;
revoke all on function public.get_room_poker_state(uuid),public.room_poker_action(uuid,text) from public,anon;
grant execute on function public.get_room_poker_state(uuid),public.room_poker_action(uuid,text) to authenticated;


-- ===== 11-poker-all-in-sidepots.sql =====

-- NFC CASINO Poker v2: All-in + side pots
-- Apply AFTER 09-online-poker.sql and 10-poker-rules-fix.sql.
-- Server-authoritative action handling; client must not write poker tables directly.

alter table public.room_poker_players
  drop constraint if exists room_poker_players_player_status_check;
alter table public.room_poker_players
  add constraint room_poker_players_player_status_check
  check (player_status in ('active','all_in','folded','winner','lost'));

create or replace function public.room_poker_action(p_round_id uuid,p_action text)
returns jsonb
language plpgsql
security definer
set search_path=public
as $$
declare
 uid uuid:=auth.uid();
 r public.room_poker_rounds%rowtype;
 me public.room_poker_players%rowtype;
 v_need bigint:=0;
 v_pay bigint:=0;
 v_active int:=0;
 v_can_act int:=0;
 v_unacted int:=0;
 v_board jsonb;
 v_deck jsonb;
 v_street text;
 v_pot bigint;
 v_next uuid;
 v_winner uuid;
 v_best bigint;
 v_score bigint;
 v_cards jsonb;
 v_player record;
 v_level bigint;
 v_prev_level bigint:=0;
 v_layer bigint;
 v_eligible int;
 v_layer_best bigint;
 v_layer_winners uuid[];
 v_winner_count int;
 v_share bigint;
 v_remainder bigint;
 v_paid bigint:=0;
 v_current_seat int;
begin
 if uid is null then raise exception 'Войди в аккаунт'; end if;
 select * into r from public.room_poker_rounds where id=p_round_id for update;
 if not found or r.status<>'playing' then raise exception 'Раздача не активна'; end if;
 if r.current_turn<>uid then raise exception 'Сейчас ход другого игрока'; end if;
 select * into me from public.room_poker_players where round_id=p_round_id and player_id=uid for update;
 if not found or me.player_status<>'active' or me.stack<=0 then raise exception 'Ты не можешь ходить'; end if;
 v_need:=greatest(0,r.current_bet-me.bet_street);

 if p_action='fold' then
  update public.room_poker_players set player_status='folded',acted=true where round_id=p_round_id and player_id=uid;
 elsif p_action='check' then
  if v_need>0 then raise exception 'Нужно уравнять ставку или сбросить карты'; end if;
  update public.room_poker_players set acted=true where round_id=p_round_id and player_id=uid;
 elsif p_action='call' then
  if v_need=0 then raise exception 'Нечего уравнивать — используй чек'; end if;
  if me.stack<v_need then raise exception 'Фишек не хватает для колла — используй All-in'; end if;
  update public.room_poker_players
     set stack=stack-v_need,bet_street=bet_street+v_need,total_bet=total_bet+v_need,
         player_status=case when stack-v_need=0 then 'all_in' else 'active' end,acted=true
   where round_id=p_round_id and player_id=uid;
  update public.room_poker_rounds set pot=pot+v_need where id=p_round_id;
 elsif p_action='raise' then
  if me.acted then raise exception 'После короткого All-in рейз не переоткрывается'; end if;
  if r.raise_count>=1 then raise exception 'На этой улице рейз уже был'; end if;
  if me.stack<=v_need+200 then raise exception 'Для рейза нужно больше фишек; используй All-in'; end if;
  v_pay:=v_need+200;
  update public.room_poker_players
     set stack=stack-v_pay,bet_street=bet_street+v_pay,total_bet=total_bet+v_pay,acted=true
   where round_id=p_round_id and player_id=uid;
  update public.room_poker_rounds set pot=pot+v_pay,current_bet=current_bet+200,raise_count=raise_count+1 where id=p_round_id;
  update public.room_poker_players set acted=false
   where round_id=p_round_id and player_id<>uid and player_status='active' and stack>0;
 elsif p_action='all_in' then
  if me.stack<=0 then raise exception 'Нет фишек для All-in'; end if;
  v_pay:=me.stack;
  update public.room_poker_players
     set stack=0,bet_street=bet_street+v_pay,total_bet=total_bet+v_pay,player_status='all_in',acted=true
   where round_id=p_round_id and player_id=uid;
  update public.room_poker_rounds set pot=pot+v_pay where id=p_round_id;
  -- A full all-in raise reopens action only if this street has not used its one raise.
  if me.bet_street+v_pay>r.current_bet and me.bet_street+v_pay-r.current_bet>=200 and r.raise_count<1 then
   update public.room_poker_rounds
      set current_bet=me.bet_street+v_pay,raise_count=raise_count+1
    where id=p_round_id;
   update public.room_poker_players set acted=false
    where round_id=p_round_id and player_id<>uid and player_status='active' and stack>0;
  elsif me.bet_street+v_pay>r.current_bet then
   -- A short all-in raise changes the amount to call but does not grant another raise.
   update public.room_poker_rounds set current_bet=me.bet_street+v_pay where id=p_round_id;
  end if;
 else
  raise exception 'Неизвестное действие';
 end if;

 select count(*) into v_active from public.room_poker_players
  where round_id=p_round_id and player_status in ('active','all_in');
 if v_active=1 then
  select player_id into v_winner from public.room_poker_players
   where round_id=p_round_id and player_status in ('active','all_in');
  select pot into v_pot from public.room_poker_rounds where id=p_round_id;
  update public.profiles set balance=balance+v_pot+(select stack from public.room_poker_players where round_id=p_round_id and player_id=v_winner) where id=v_winner;
  update public.profiles p set balance=p.balance+rp.stack
   from public.room_poker_players rp where rp.round_id=p_round_id and rp.player_id<>v_winner;
  update public.room_poker_players
   set player_status=case when player_id=v_winner then 'winner' else player_status end,
       payout=case when player_id=v_winner then v_pot else 0 end
   where round_id=p_round_id;
  update public.room_poker_rounds set status='finished',street='showdown',current_turn=null,finished_at=now() where id=p_round_id;
  update public.game_rooms set status='waiting' where id=r.room_id;
  return jsonb_build_object('finished',true,'winner',v_winner,'payout',v_pot,'reason','all_others_folded');
 end if;

 select count(*) into v_can_act from public.room_poker_players
  where round_id=p_round_id and player_status='active' and stack>0;
 select count(*) into v_unacted from public.room_poker_players
  where round_id=p_round_id and player_status='active' and stack>0
    and (not acted or bet_street<(select current_bet from public.room_poker_rounds where id=p_round_id));

 if v_unacted=0 then
  v_board:=r.board; v_deck:=r.deck; v_street:=r.street;
  -- If nobody can act, or only one player can still act against all-ins,
  -- deal the remaining community cards automatically.
  if v_can_act<=1 then
   while v_street<>'river' loop
    if v_street='preflop' then
     v_board:=jsonb_build_array(v_deck->12,v_deck->13,v_deck->14); v_street:='flop';
    elsif v_street='flop' then
     v_board:=v_board||jsonb_build_array(v_deck->15); v_street:='turn';
    elsif v_street='turn' then
     v_board:=v_board||jsonb_build_array(v_deck->16); v_street:='river';
    end if;
   end loop;
  elsif v_street='preflop' then
   v_board:=jsonb_build_array(v_deck->12,v_deck->13,v_deck->14); v_street:='flop';
  elsif v_street='flop' then
   v_board:=v_board||jsonb_build_array(v_deck->15); v_street:='turn';
  elsif v_street='turn' then
   v_board:=v_board||jsonb_build_array(v_deck->16); v_street:='river';
  end if;

  if v_street='river' then
   -- Return any uncommitted stacks, then distribute each contribution layer
   -- only among non-folded players who contributed to that layer.
   update public.profiles p set balance=p.balance+rp.stack
    from public.room_poker_players rp where rp.round_id=p_round_id and rp.player_id=p.id;
   for v_level in
    select distinct total_bet from public.room_poker_players
     where round_id=p_round_id and total_bet>0 order by total_bet
   loop
    select count(*) into v_eligible from public.room_poker_players
     where round_id=p_round_id and total_bet>=v_level and player_status<>'folded';
    if v_eligible=0 then
     select count(*) into v_eligible from public.room_poker_players
      where round_id=p_round_id and player_status<>'folded';
    end if;
    if v_eligible>0 then
     select (v_level-v_prev_level)*count(*) into v_layer
      from public.room_poker_players where round_id=p_round_id and total_bet>=v_level;
     v_layer_best:=-1; v_layer_winners:='{}';
     for v_player in
      select * from public.room_poker_players
       where round_id=p_round_id and player_status<>'folded'
         and (total_bet>=v_level or not exists(
           select 1 from public.room_poker_players q where q.round_id=p_round_id
             and q.total_bet>=v_level and q.player_status<>'folded'))
     loop
      v_cards:=v_player.hole_cards||v_board;
      v_score:=public._poker_eval7(v_cards);
      if v_score>v_layer_best then
       v_layer_best:=v_score; v_layer_winners:=array[v_player.player_id];
      elsif v_score=v_layer_best then
       v_layer_winners:=array_append(v_layer_winners,v_player.player_id);
      end if;
     end loop;
     v_winner_count:=cardinality(v_layer_winners);
     if v_winner_count>0 then
      v_share:=v_layer/v_winner_count;
      v_remainder:=v_layer%v_winner_count;
      for v_player in
       select player_id from public.room_poker_players
        where round_id=p_round_id and player_id=any(v_layer_winners) order by seat_no
      loop
       v_paid:=v_share+case when v_remainder>0 then 1 else 0 end;
       if v_remainder>0 then v_remainder:=v_remainder-1; end if;
       update public.profiles set balance=balance+v_paid where id=v_player.player_id;
       update public.room_poker_players set payout=payout+v_paid where round_id=p_round_id and player_id=v_player.player_id;
      end loop;
     end if;
    end if;
    v_prev_level:=v_level;
   end loop;
   update public.room_poker_players
    set player_status=case when payout>0 then 'winner' when player_status='folded' then 'folded' else 'lost' end
    where round_id=p_round_id;
   update public.room_poker_rounds set status='finished',street='showdown',board=v_board,current_turn=null,finished_at=now() where id=p_round_id;
   update public.game_rooms set status='waiting' where id=r.room_id;
   return jsonb_build_object('finished',true,'side_pots',true,'board',v_board);
  end if;
  update public.room_poker_players set bet_street=0,acted=false
   where round_id=p_round_id and player_status='active' and stack>0;
  update public.room_poker_rounds set street=v_street,board=v_board,deck=v_deck,current_bet=0,raise_count=0 where id=p_round_id;
 end if;

 select player_id into v_next from public.room_poker_players
  where round_id=p_round_id and player_status='active' and stack>0 and (not acted or bet_street<
   (select current_bet from public.room_poker_rounds where id=p_round_id))
  order by seat_no limit 1;
 if v_next is null then
  -- All remaining players are all-in; the next invocation is not needed.
  -- The branch above should already have run the board to showdown.
  select player_id into v_next from public.room_poker_players
   where round_id=p_round_id and player_status='active' and stack>0 order by seat_no limit 1;
 end if;
 update public.room_poker_rounds set current_turn=v_next where id=p_round_id;
 return jsonb_build_object('finished',false,'next_turn',v_next);
end;
$$;

revoke all on function public.room_poker_action(uuid,text) from public,anon;
grant execute on function public.room_poker_action(uuid,text) to authenticated;
