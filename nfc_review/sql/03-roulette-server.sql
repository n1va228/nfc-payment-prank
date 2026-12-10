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
