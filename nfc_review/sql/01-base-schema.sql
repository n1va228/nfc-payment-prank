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
