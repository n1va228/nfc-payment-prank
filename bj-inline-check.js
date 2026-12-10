(async()=>{
 let p=await requirePlayer();if(!p)return;
 const start=$('bjStart'),hit=$('bjHit'),stand=$('bjStand'),betField=$('betField');
 const suits={ '♠':'black','♣':'black','♥':'red','♦':'red' };
 const cardHtml=c=>`<div class="playing-card ${suits[c.suit]||''}"><span class="rank">${c.rank}</span><span class="suit">${c.suit}</span></div>`;
 function render(d){
  $('playerCards').innerHTML=(d.player_hand||[]).map(cardHtml).join('');
  $('dealerCards').innerHTML=d.dealer_hidden?cardHtml(d.dealer_hand[0])+'<div class="card-back">?</div>':(d.dealer_hand||[]).map(cardHtml).join('');
  $('playerScore').textContent=d.player_score??'—';
  $('dealerScore').textContent=d.dealer_hidden?'?':(d.dealer_score??'—');
  betField.classList.toggle('hidden',!d.finished);
  hit.disabled=!!d.finished;stand.disabled=!!d.finished;start.disabled=!d.finished;
 }
 function message(d){
  const names={active:'Твой ход. Возьми карту или остановись.',win:'Победа! Выплата '+fmt(d.payout)+' ₸, чистый выигрыш +'+fmt(d.net_profit)+' ₸.',lose:'Дилер выиграл. Ставка проиграна.',bust:'Перебор! Ты набрал больше 21. Ставка проиграна.',push:'Ничья. Ставка возвращена.',blackjack:'БЛЭКДЖЕК! Выплата 3:2 — '+fmt(d.payout)+' ₸.',dealer_blackjack:'У дилера блэкджек. Эта раздача проиграна.'};
  $('bjMessage').textContent=names[d.status]||'Раздача завершена.';
 }
 async function action(name,bet){
  [start,hit,stand].forEach(b=>b.disabled=true);$('bjMessage').textContent='Обрабатываем раздачу на сервере…';
  try{
   const args={action_name:name};if(bet!==undefined)args.bet_amount=bet;
   const {data,error}=await nfcClient.rpc('blackjack_action',args);if(error)throw error;
   render(data);message(data);p=await getProfile();renderHeader(p);
   if(data.finished){start.disabled=false;}else{hit.disabled=false;stand.disabled=false;}
  }catch(e){$('bjMessage').textContent=e.message;start.disabled=false;}
 }
 start.onclick=()=>{const bet=Number($('bjBet').value);if(!Number.isInteger(bet)||bet<100||bet>10000||bet%100!==0){$('bjMessage').textContent='Ставка от 100 до 10 000 с шагом 100.';return;}action('start',bet);};
 hit.onclick=()=>action('hit');stand.onclick=()=>action('stand');
})();