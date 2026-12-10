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
