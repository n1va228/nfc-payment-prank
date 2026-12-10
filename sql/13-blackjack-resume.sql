-- NFC CASINO: restore an unfinished solo blackjack hand after page reload.
-- Safe read-only RPC: does not expose the remaining deck and does not change balance.
create or replace function public.blackjack_resume()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  s public.blackjack_sessions%rowtype;
begin
  if uid is null then raise exception 'Сначала войди в аккаунт'; end if;
  select * into s
    from public.blackjack_sessions
   where player_id = uid and status = 'active'
   order by created_at desc
   limit 1;
  if not found then
    return jsonb_build_object('status','none','finished',true);
  end if;
  return jsonb_build_object(
    'status','active',
    'player_hand',s.player_hand,
    'dealer_hand',jsonb_build_array(s.dealer_hand->0),
    'dealer_hidden',true,
    'player_score',public._bj_hand_value(s.player_hand),
    'bet',s.bet,
    'finished',false
  );
end;
$$;
revoke all on function public.blackjack_resume() from public, anon;
grant execute on function public.blackjack_resume() to authenticated;
