-- NFC CASINO: solo dice vs computer (server-authoritative result and balance)
-- Run once in Supabase SQL Editor after base schema and game_results exist.
create or replace function public.play_solo_dice(p_bet bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  player_a integer; player_b integer; dealer_a integer; dealer_b integer;
  player_total integer; dealer_total integer;
  payout_amount bigint := 0; new_balance bigint; outcome text;
begin
  if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
  if p_bet is null or p_bet < 100 or p_bet > 5000 or p_bet % 100 <> 0 then
    raise exception 'Ставка должна быть от 100 до 5 000 фишек с шагом 100';
  end if;
  update public.profiles set balance=balance-p_bet
   where id=uid and balance>=p_bet returning balance into new_balance;
  if not found then raise exception 'Недостаточно фишек'; end if;
  player_a := floor(random()*6)::integer+1;
  player_b := floor(random()*6)::integer+1;
  dealer_a := floor(random()*6)::integer+1;
  dealer_b := floor(random()*6)::integer+1;
  player_total := player_a+player_b; dealer_total := dealer_a+dealer_b;
  if player_total > dealer_total then payout_amount := p_bet*2; outcome := 'win';
  elsif player_total < dealer_total then payout_amount := 0; outcome := 'loss';
  else payout_amount := p_bet; outcome := 'draw'; end if;
  update public.profiles set balance=balance+payout_amount,
    games=games+1,
    wins=wins+case when outcome='win' then 1 else 0 end,
    losses=losses+case when outcome='loss' then 1 else 0 end,
    net_profit=net_profit+(payout_amount-p_bet),
    total_wagered=total_wagered+p_bet,
    total_returned=total_returned+payout_amount
   where id=uid returning balance into new_balance;
  insert into public.game_results(player_id,game,bet,payout) values(uid,'dice',p_bet,payout_amount);
  return jsonb_build_object('player_dice',jsonb_build_array(player_a,player_b),
    'dealer_dice',jsonb_build_array(dealer_a,dealer_b),
    'player_total',player_total,'dealer_total',dealer_total,'outcome',outcome,
    'bet',p_bet,'payout',payout_amount,'net_profit',payout_amount-p_bet,'balance',new_balance);
end; $$;
revoke all on function public.play_solo_dice(bigint) from public, anon;
grant execute on function public.play_solo_dice(bigint) to authenticated;
