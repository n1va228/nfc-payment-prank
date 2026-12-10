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
