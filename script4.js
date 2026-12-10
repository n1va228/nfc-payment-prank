
(async()=>{
 const p=await requirePlayer();if(!p)return;
 const labels={slots:'Слоты',roulette:'Рулетка',blackjack:'Блэкджек',poker:'Покер',dice:'Кости'};
 let current=null,channel=null,activeDiceRound=null,activeRouletteRound=null,activeBlackjackRound=null,activePokerRound=null,memberPoll=null;
 const msg=t=>$('roomMsg').textContent=t||'';
 async function loadPublic(){const box=$('publicRooms');const {data,error}=await nfcClient.rpc('list_public_game_rooms');if(error){box.textContent=error.message;return;}if(!data?.length){box.textContent='Пока нет открытых комнат. Создай первую!';return;}box.innerHTML=data.map(r=>`<div class="room-row"><div><b>${labels[r.game]||r.game}</b><div class="muted">Создатель: ${esc(r.host_name)} · Игроков: ${r.players}/${r.max_players}</div><span class="room-code" style="font-size:15px">${esc(r.code)}</span></div><button data-join="${esc(r.code)}">Присоединиться</button></div>`).join('');box.querySelectorAll('[data-join]').forEach(b=>b.onclick=()=>join(b.dataset.join));}
 async function showRoom(room){
  current=room;activeDiceRound=null;activeRouletteRound=null;
  $('dicePanel').classList.toggle('hidden',room.game!=='dice');
  $('roulettePanel').classList.toggle('hidden',room.game!=='roulette');
  $('blackjackPanel').classList.toggle('hidden',room.game!=='blackjack');
  $('pokerPanel').classList.toggle('hidden',room.game!=='poker');
  $('diceRoundMsg').textContent='Ожидаем начала раунда.';$('diceResults').innerHTML='';$('roomBjMsg').textContent='Ожидаем начала раздачи.';$('roomBjPlayers').innerHTML='';$('roomBjDealer').innerHTML='';
  $('activeRoom').classList.remove('hidden');$('activeCode').textContent=room.code;$('roomGame').textContent=labels[room.game]||room.game;
  await refreshMembers();
  if(room.game==='dice')await loadDiceState();
  if(room.game==='roulette')await loadRouletteState();
  if(room.game==='blackjack')await loadRoomBlackjackState();
  if(room.game==='poker')await loadRoomPokerState();
  if(channel)await nfcClient.removeChannel(channel);
  channel=nfcClient.channel('room-'+room.id)
   .on('postgres_changes',{event:'*',schema:'public',table:'game_room_members',filter:'room_id=eq.'+room.id},()=>refreshMembers())
   .on('postgres_changes',{event:'UPDATE',schema:'public',table:'game_rooms',filter:'id=eq.'+room.id},()=>refreshMembers())
   .on('postgres_changes',{event:'*',schema:'public',table:'room_dice_rounds',filter:'room_id=eq.'+room.id},()=>{if(current?.game==='dice')loadDiceState();})
   .on('postgres_changes',{event:'*',schema:'public',table:'room_dice_rolls'},()=>{if(current?.game==='dice')loadDiceState();})
   .on('postgres_changes',{event:'*',schema:'public',table:'room_roulette_rounds',filter:'room_id=eq.'+room.id},()=>{if(current?.game==='roulette')loadRouletteState();})
   .on('postgres_changes',{event:'*',schema:'public',table:'room_roulette_bets'},()=>{if(current?.game==='roulette')loadRouletteState();})
   .on('postgres_changes',{event:'*',schema:'public',table:'room_blackjack_rounds',filter:'room_id=eq.'+room.id},()=>{if(current?.game==='blackjack')loadRoomBlackjackState();})
   .on('postgres_changes',{event:'*',schema:'public',table:'room_blackjack_players'},()=>{if(current?.game==='blackjack')loadRoomBlackjackState();})
   .on('postgres_changes',{event:'*',schema:'public',table:'room_poker_rounds',filter:'room_id=eq.'+room.id},()=>{if(current?.game==='poker')loadRoomPokerState();})
   .on('postgres_changes',{event:'*',schema:'public',table:'room_poker_players'},()=>{if(current?.game==='poker')loadRoomPokerState();})
   .subscribe(s=>{$('roomStatus').textContent=s==='SUBSCRIBED'?'Вы подключены к обновлениям в реальном времени.':'Статус соединения: '+s;});
  if(memberPoll)clearInterval(memberPoll);
  memberPoll=setInterval(()=>{if(current?.id===room.id){refreshMembers();if(current.game==='dice')loadDiceState();if(current.game==='roulette')loadRouletteState();if(current.game==='blackjack')loadRoomBlackjackState();if(current.game==='poker')loadRoomPokerState();}},2000);
  await loadPublic();
 }
 async function refreshMembers(){if(!current)return;const {data,error}=await nfcClient.from('game_room_members').select('player_id,username,joined_at').eq('room_id',current.id).order('joined_at');if(error){$('memberList').textContent=error.message;return;}$('memberCount').textContent='('+data.length+')';$('memberList').innerHTML=data.map(m=>`<div class="member"><span class="member-dot"></span><b>${esc(m.username)}</b>${m.player_id===p.id?'<span class="muted">(ты)</span>':''}${m.player_id===current.host_id?'<span class="muted">👑 хост</span>':''}</div>`).join('')||'Нет игроков';}
 async function join(code){msg('Подключаемся…');const {data,error}=await nfcClient.rpc('join_game_room',{p_code:code});if(error){msg(error.message);return;}msg('');await showRoom(data);$('activeRoom').scrollIntoView({behavior:'smooth',block:'start'});}
 async function loadDiceState(){
  if(!current||current.game!=='dice')return;
  const {data:rounds,error}=await nfcClient.from('room_dice_rounds').select('*').eq('room_id',current.id).order('created_at',{ascending:false}).limit(1);
  if(error){$('diceRoundMsg').textContent=error.message;return;}
  const rr=rounds?.[0];activeDiceRound=rr||null;
  if(!rr){$('diceRoundMsg').textContent='Ожидаем начала раунда.';$('diceResults').innerHTML='';$('roomBjMsg').textContent='Ожидаем начала раздачи.';$('roomBjPlayers').innerHTML='';$('roomBjDealer').innerHTML='';$('startDice').disabled=p.id!==current.host_id;$('rollDice').disabled=true;return;}
  const {data:rolls,error:re}=await nfcClient.from('room_dice_rolls').select('player_id,username,die_one,die_two').eq('round_id',rr.id).order('rolled_at');
  if(re){$('diceRoundMsg').textContent=re.message;return;}
  const mine=rolls.some(x=>x.player_id===p.id);const finished=rr.status==='finished';
  $('diceRoundMsg').textContent=finished?'Раунд завершён. Победитель получил банк.':`Бросили кости: ${rolls.length}/${rr.players_count}. ${mine?'Ты уже бросил кости.':'Твой ход — бросай кости.'}`;
  $('diceResults').innerHTML=rolls.map(x=>`<div class="dice-result"><span><b>${esc(x.username)}</b></span><b>🎲 ${x.die_one} + ${x.die_two} = ${x.die_one+x.die_two}</b></div>`).join('')||'Пока никто не бросил.';
  $('startDice').disabled=p.id!==current.host_id||!finished;$('rollDice').disabled=finished||mine;
 }
 $('startDice').onclick=async()=>{if(!current||current.game!=='dice')return;$('startDice').disabled=true;const bet=Number($('diceBet').value);const {error}=await nfcClient.rpc('start_dice_round',{p_room_id:current.id,p_bet:bet});if(error){$('diceRoundMsg').textContent=error.message;await loadDiceState();return;}await loadDiceState();};
 $('rollDice').onclick=async()=>{if(!activeDiceRound)return;$('rollDice').disabled=true;const {data,error}=await nfcClient.rpc('roll_dice',{p_round_id:activeDiceRound.id});if(error){$('diceRoundMsg').textContent=error.message;await loadDiceState();return;}$('diceRoundMsg').textContent=`Твой результат: ${data.die_one} + ${data.die_two} = ${data.total}. Бросили: ${data.rolled}/${data.players_count}.`;await loadDiceState();const {data:profile}=await nfcClient.from('profiles').select('username,balance').eq('id',p.id).single();if(profile){const u=$('userSummary');if(u)u.innerHTML=`<span class="nick">${esc(profile.username)}</span><span class="money">${fmt(profile.balance)} ₸</span>`;}};

 const bjScore=hand=>{let total=0,aces=0;for(const c of hand){if(c.rank==='A'){total+=11;aces++;}else total+=c.value;}while(total>21&&aces>0){total-=10;aces--;}return total;};
 const bjCard=c=>`<span style="display:inline-flex;flex-direction:column;justify-content:space-between;width:42px;height:58px;padding:5px;border-radius:7px;background:#f8f7f0;color:${['♥','♦'].includes(c.suit)?'#c52d48':'#182338'};font-weight:900;margin:2px"><b>${esc(c.rank)}</b><b style="align-self:flex-end">${esc(c.suit)}</b></span>`;
 async function loadRoomBlackjackState(){
  if(!current||current.game!=='blackjack')return;
  const {data,error}=await nfcClient.rpc('get_room_blackjack_state',{p_room_id:current.id});
  if(error){$('roomBjMsg').textContent=error.message;return;}
  const rr=data?.round||null;const players=data?.players||[];activeBlackjackRound=rr;
  if(!rr){
   $('roomBjMsg').textContent='Ожидаем начала раздачи. За столом нужно минимум два игрока.';
   $('roomBjDealer').innerHTML='';$('roomBjPlayers').innerHTML='';
   $('startRoomBj').disabled=p.id!==current.host_id;$('roomBjHit').disabled=true;$('roomBjStand').disabled=true;return;
  }
  const finished=rr.status==='finished';const mine=players.find(x=>x.player_id===p.id);
  const dealerScore=finished?bjScore(rr.dealer_hand):null;
  const myTurn=!finished&&rr.current_turn===p.id&&mine?.player_status==='active';
  $('roomBjMsg').textContent=finished?'Раздача завершена. Выплаты начислены.':myTurn?'Твой ход! Возьми карту или остановись.':`Ход игрока: ${players.find(x=>x.player_id===rr.current_turn)?.username||'ожидание'}.`;
  $('roomBjDealer').innerHTML=`<div class="dice-result"><b>Дилер ${finished?'('+dealerScore+')':''}</b><span>${rr.dealer_hand.map(bjCard).join('')}${finished?'':'<span class="card-back">?</span>'}</span></div>`;
  $('roomBjPlayers').innerHTML=players.map(x=>{
   const own=x.player_id===p.id;const cards=x.hand||[];const score=x.score;
   const status=({active:'Ходит',stood:'Остановился',bust:'Перебор',blackjack:'Блэкджек',finished:'Завершено'})[x.player_status]||x.player_status;
   const cardsHtml=cards.length?cards.map(bjCard).join(''):(finished?'':'<span class="muted">Карты скрыты</span>');
   const scoreHtml=score===null||score===undefined?'':`<b style="margin-left:6px">${score}</b>`;
   return `<div class="dice-result" style="display:block"><div style="display:flex;justify-content:space-between;gap:8px"><b>${esc(x.username)}${own?' (ты)':''}</b><span>${status}${finished?' · выплата '+fmt(x.payout)+' ₸':''}</span></div><div style="margin-top:6px">${cardsHtml}${scoreHtml}</div></div>`;
  }).join('');
  $('startRoomBj').disabled=p.id!==current.host_id||!finished;
  $('roomBjHit').disabled=!myTurn;$('roomBjStand').disabled=!myTurn;
 }
 $('startRoomBj').onclick=async()=>{if(!current)return;$('startRoomBj').disabled=true;const bet=Number($('roomBjBet').value);const {data,error}=await nfcClient.rpc('start_room_blackjack',{p_room_id:current.id,p_bet:bet});if(error){$('roomBjMsg').textContent=error.message;await loadRoomBlackjackState();return;}await loadRoomBlackjackState();};
 async function roomBjAction(action){if(!activeBlackjackRound)return;$('roomBjHit').disabled=true;$('roomBjStand').disabled=true;const {data,error}=await nfcClient.rpc('room_blackjack_action',{p_round_id:activeBlackjackRound.id,p_action:action});if(error){$('roomBjMsg').textContent=error.message;await loadRoomBlackjackState();return;}await loadRoomBlackjackState();const {data:profile}=await nfcClient.from('profiles').select('username,balance').eq('id',p.id).single();if(profile){const u=$('userSummary');if(u)u.innerHTML=`<span class="nick">${esc(profile.username)}</span><span class="money">${fmt(profile.balance)} ₸</span>`;}}
 $('roomBjHit').onclick=()=>roomBjAction('hit');$('roomBjStand').onclick=()=>roomBjAction('stand');

 const pokerCard=c=>{const rank=({14:'A',13:'K',12:'Q',11:'J'})[c.rank]||String(c.rank);const red=['♥','♦'].includes(c.suit);return `<span class="poker-card ${red?'red':''}"><b>${rank}</b><b>${esc(c.suit)}</b></span>`;};
 const pokerBack=()=>'<span class="poker-card back">♠</span>';
 async function loadRoomPokerState(){
  if(!current||current.game!=='poker')return;
  const {data,error}=await nfcClient.rpc('get_room_poker_state',{p_room_id:current.id});
  if(error){$('pokerMsg').textContent=error.message;return;}
  const rr=data?.round||null,players=data?.players||[];activePokerRound=rr;
  if(!rr){$('pokerMsg').textContent='Ожидаем начала раздачи. За столом нужно от 2 до 6 игроков.';$('pokerBoard').innerHTML='<span class="poker-placeholder">Общие карты появятся здесь</span>';$('pokerPlayers').innerHTML='';$('pokerPot').textContent='—';$('startPoker').disabled=p.id!==current.host_id;$('pokerFold').disabled=$('pokerCheck').disabled=$('pokerCall').disabled=$('pokerRaise').disabled=$('pokerAllIn').disabled=true;return;}
  const mine=players.find(x=>x.player_id===p.id);const myTurn=rr.status==='playing'&&rr.current_turn===p.id&&mine?.player_status==='active'&&Number(mine?.stack)>0;
  const due=Math.max(0,rr.current_bet-(mine?.bet_street||0));
  $('pokerPot').textContent=fmt(rr.pot||0);
  $('pokerMsg').textContent=rr.status==='finished'?'Раздача завершена · банк распределён':myTurn?`ТВОЙ ХОД · к уравниванию ${fmt(due)} ₸`:`${String(rr.street||'').toUpperCase()} · ход: ${players.find(x=>x.player_id===rr.current_turn)?.username||'—'}`;
  $('pokerBoard').innerHTML=(rr.board||[]).map(pokerCard).join('')||'<span class="poker-placeholder">Общие карты появятся здесь</span>';
  const positions=['pos0','pos1','pos2','pos3','pos4','pos5'];
  $('pokerPlayers').innerHTML=players.map((x,i)=>{const own=x.player_id===p.id;const cards=x.hole_cards||[];const status=({active:'В игре',all_in:'ALL-IN',folded:'FOLD',winner:'ПОБЕДИТЕЛЬ',lost:'Выбыл'})[x.player_status]||x.player_status;const payout=rr.status==='finished'&&Number(x.payout)>0?` · +${fmt(x.payout)} ₸`:'';const shown=cards.length?cards.map(pokerCard).join(''):(rr.status==='finished'?'':pokerBack()+pokerBack());return `<div class="poker-seat ${positions[i%6]} ${own?'me':''} ${x.player_status==='winner'?'winner':''}"><div class="seat-name">${esc(x.username)}${own?' · ТЫ':''}</div><div class="seat-meta">Стек ${fmt(x.stack)} ₸</div><div class="seat-cards">${shown}</div><div class="seat-status">${status}${payout}</div></div>`;}).join('');
  $('startPoker').disabled=p.id!==current.host_id||rr.status!=='finished';
  $('pokerFold').disabled=!myTurn;$('pokerCheck').disabled=!myTurn||rr.current_bet>(mine?.bet_street||0);
  $('pokerCall').disabled=!myTurn||rr.current_bet<=(mine?.bet_street||0);
  $('pokerRaise').disabled=!myTurn||!!mine.acted||Number(rr.raise_count||0)>=1||mine.stack<due+200;
  $('pokerAllIn').disabled=!myTurn||Number(mine?.stack)<=0;
 }
 $('startPoker').onclick=async()=>{if(!current)return;$('startPoker').disabled=true;const {error}=await nfcClient.rpc('start_room_poker',{p_room_id:current.id,p_buyin:Number($('pokerBuyin').value)});if(error)$('pokerMsg').textContent=error.message;await loadRoomPokerState();};
 async function pokerAction(action){if(!activePokerRound)return;['pokerFold','pokerCheck','pokerCall','pokerRaise','pokerAllIn'].forEach(id=>$(id).disabled=true);const {error}=await nfcClient.rpc('room_poker_action',{p_round_id:activePokerRound.id,p_action:action});if(error)$('pokerMsg').textContent=error.message;await loadRoomPokerState();const {data:profile}=await nfcClient.from('profiles').select('username,balance').eq('id',p.id).single();if(profile){const u=$('userSummary');if(u)u.innerHTML=`<span class="nick">${esc(profile.username)}</span><span class="money">${fmt(profile.balance)} ₸</span>`;}}
 $('pokerFold').onclick=()=>pokerAction('fold');$('pokerCheck').onclick=()=>pokerAction('check');$('pokerCall').onclick=()=>pokerAction('call');$('pokerRaise').onclick=()=>pokerAction('raise');$('pokerAllIn').onclick=()=>{if(confirm('Поставить все оставшиеся фишки?'))pokerAction('all_in');};
 async function loadRouletteState(){
  if(!current||current.game!=='roulette')return;
  const {data:rounds,error}=await nfcClient.from('room_roulette_rounds').select('*').eq('room_id',current.id).order('created_at',{ascending:false}).limit(1);
  if(error){$('rouletteRoundMsg').textContent=error.message;return;}
  const rr=rounds?.[0];activeRouletteRound=rr||null;
  if(!rr){$('rouletteRoundMsg').textContent='Хост может открыть новый раунд.';$('rouletteBets').innerHTML='';$('startRoulette').disabled=p.id!==current.host_id;$('placeRouletteBet').disabled=true;$('resolveRoulette').disabled=true;return;}
  const {data:bets,error:be}=await nfcClient.from('room_roulette_bets').select('player_id,username,bet_amount,bet_type,bet_choice,payout').eq('round_id',rr.id).order('created_at');
  if(be){$('rouletteRoundMsg').textContent=be.message;return;}
  const mine=bets.some(b=>b.player_id===p.id);const finished=rr.status==='finished';
  $('rouletteRoundMsg').textContent=finished?`Результат: ${rr.result_number} (${rr.result_color==='red'?'красное':rr.result_color==='black'?'чёрное':'зелёное'}). Можно открыть следующий раунд.`:`Ставки приняты: ${bets.length}/${rr.players_count}. ${mine?'Твоя ставка уже принята.':'Сделай свою ставку.'}`;
  $('rouletteBets').innerHTML=bets.map(b=>`<div class="dice-result"><span><b>${esc(b.username)}</b> · ${fmt(b.bet_amount)} ₸ · ${esc(b.bet_type==='number'?'число':b.bet_type==='color'?'цвет':'чётность')}: ${esc(b.bet_choice)}</span><b>${finished?`Выплата: ${fmt(b.payout)} ₸`:'Принята'}</b></div>`).join('')||'Пока нет ставок.';
  $('startRoulette').disabled=p.id!==current.host_id||!finished;
  $('placeRouletteBet').disabled=finished||mine;
  $('resolveRoulette').disabled=p.id!==current.host_id||finished||bets.length!==rr.players_count;
 }
 $('rouletteType').onchange=()=>{const t=$('rouletteType').value;const sel=$('rouletteChoice');if(t==='color')sel.innerHTML='<option value="red">Красное</option><option value="black">Чёрное</option>';else if(t==='parity')sel.innerHTML='<option value="even">Чётное</option><option value="odd">Нечётное</option>';else sel.innerHTML=Array.from({length:37},(_,i)=>`<option value="${i}">${i}</option>`).join('');};
 $('startRoulette').onclick=async()=>{if(!current)return;const {data,error}=await nfcClient.rpc('start_online_roulette_round',{p_room_id:current.id});if(error){$('rouletteRoundMsg').textContent=error.message;return;}await loadRouletteState();};
 $('placeRouletteBet').onclick=async()=>{if(!activeRouletteRound)return;const bet=Number($('rouletteBet').value);const {error}=await nfcClient.rpc('place_online_roulette_bet',{p_round_id:activeRouletteRound.id,p_bet:bet,p_type:$('rouletteType').value,p_choice:$('rouletteChoice').value});if(error){$('rouletteRoundMsg').textContent=error.message;return;}await loadRouletteState();};
 $('resolveRoulette').onclick=async()=>{if(!activeRouletteRound)return;const {data,error}=await nfcClient.rpc('resolve_online_roulette_round',{p_round_id:activeRouletteRound.id});if(error){$('rouletteRoundMsg').textContent=error.message;return;}await loadRouletteState();const {data:profile}=await nfcClient.from('profiles').select('username,balance').eq('id',p.id).single();if(profile){const u=$('userSummary');if(u)u.innerHTML=`<span class="nick">${esc(profile.username)}</span><span class="money">${fmt(profile.balance)} ₸</span>`;}};
 document.querySelectorAll('[data-create]').forEach(b=>b.onclick=async()=>{b.disabled=true;msg('Создаём комнату…');try{const {data,error}=await nfcClient.rpc('create_game_room',{p_game:b.dataset.create,p_private:true});if(error)throw error;msg('');await showRoom(data);$('activeRoom').scrollIntoView({behavior:'smooth',block:'start'});}catch(e){msg(e.message);}finally{b.disabled=false;}});
 $('joinBtn').onclick=()=>{const c=$('joinCode').value.trim().toUpperCase();if(!/^[A-F0-9]{6}$/.test(c)){msg('Введи шестизначный код из букв A–F и цифр.');return;}join(c);};
 $('joinCode').addEventListener('keydown',e=>{if(e.key==='Enter')$('joinBtn').click();});
 $('leaveRoom').onclick=async()=>{if(!current)return;const {error}=await nfcClient.rpc('leave_game_room',{p_room_id:current.id});if(error){msg(error.message);return;}if(channel){await nfcClient.removeChannel(channel);channel=null;}if(memberPoll){clearInterval(memberPoll);memberPoll=null;}current=null;$('activeRoom').classList.add('hidden');loadPublic();};
 $('copyCode').onclick=()=>GenCopy(current?.code||'');
 function GenCopy(s){if(navigator.clipboard?.writeText)navigator.clipboard.writeText(s).then(()=>msg('Код скопирован.')).catch(()=>msg('Не удалось скопировать код.'));else msg('Код комнаты: '+s);}
 $('refreshRooms').onclick=loadPublic;await loadPublic();
})();
