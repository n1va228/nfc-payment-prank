(async()=>{
 let p=await requirePlayer();if(!p)return;
 const redNums=[1,3,5,7,9,12,14,16,18,19,21,23,25,27,30,32,34,36];
 const wheelOrder=[0,32,15,19,4,21,2,25,17,34,6,27,13,36,11,30,8,23,10,5,24,16,33,1,20,14,31,9,22,18,29,7,28,12,35,3,26];
 const labels=$('wheelLabels');
 wheelOrder.forEach((n,i)=>{const a=i*360/37+180/37;const el=document.createElement('span');el.className='wheel-number';el.textContent=n;el.style.transform=`rotate(${a}deg) translateY(-${wheel.clientWidth*.405}px) rotate(${-a}deg)`;labels.append(el);});
 let wheelRotation=0;
 let selected={color:'red',parity:'even',number:'7'};
 const type=$('betType'),grid=$('numberGrid'),wheel=$('wheel');
 for(let n=0;n<=36;n++){const b=document.createElement('button');b.type='button';b.className='num '+(n===0?'green-num':redNums.includes(n)?'red-num':'black-num')+(n===7?' active':'');b.textContent=n;b.dataset.choice=String(n);b.onclick=()=>{selected.number=String(n);grid.querySelectorAll('.num').forEach(x=>x.classList.toggle('active',x===b));};grid.append(b);}
 function choices(container,key){container.querySelectorAll('[data-choice]').forEach(b=>b.onclick=()=>{selected[key]=b.dataset.choice;container.querySelectorAll('[data-choice]').forEach(x=>x.classList.toggle('active',x===b));});}
 choices($('colorChoice'),'color');choices($('parityChoice'),'parity');
 type.onchange=()=>{ $('colorChoice').classList.toggle('hidden',type.value!=='color');$('parityChoice').classList.toggle('hidden',type.value!=='parity');$('numberChoice').classList.toggle('hidden',type.value!=='number');};
 const colorNames={red:'красное',black:'чёрное',green:'зеро'};
 const btn=$('rouletteSpin');
 btn.onclick=async()=>{
  const bet=Number($('rouletteBet').value),kind=type.value,choice=selected[kind];
  if(!Number.isInteger(bet)||bet<100||bet>10000){$('rouletteMessage').textContent='Ставка должна быть от 100 до 10 000.';return;}
  btn.disabled=true;$('rouletteMessage').textContent='Колесо вращается…';$('rouletteResult').innerHTML='<span class="result-placeholder">🎡</span>';$('resultHint').textContent='Шарик уже в движении…';
  try{
   const {data,error}=await nfcClient.rpc('play_roulette',{bet_amount:bet,bet_type:kind,bet_choice:choice});if(error)throw error;
   const n=data.number;const c=data.color;
   const pocketIndex=wheelOrder.indexOf(n);const step=360/37;const target=((360-(pocketIndex*step+step/2))%360+360)%360;wheelRotation+=360*6+target-(wheelRotation%360);wheel.style.transform=`rotate(${wheelRotation}deg)`;
   await new Promise(resolve=>setTimeout(resolve,5350));
   $('rouletteResult').innerHTML=`<span class="ball ${c}">${n}</span><b>${c==='green'?'ЗЕРО':c==='red'?'КРАСНОЕ':'ЧЁРНОЕ'}</b>`;$('resultHint').textContent='Результат подтверждён сервером';
   const choiceText=kind==='number'?'число '+choice:kind==='color'?colorNames[choice]:(choice==='even'?'чётное':'нечётное');
   $('rouletteMessage').textContent=data.won?`ПОБЕДА! Выпало ${n}. Твоя ставка «${choiceText}». Выплата ${fmt(data.payout)} ₸, чистый выигрыш +${fmt(data.net_profit)} ₸.`:`Не повезло. Выпало ${n}. Твоя ставка «${choiceText}» проиграла ${fmt(bet)} ₸.`;
   p=await getProfile();renderHeader(p);
  }catch(e){wheel.classList.remove('wheel-spin');$('rouletteResult').innerHTML='<span class="result-placeholder">!</span>';$('resultHint').textContent='Не удалось завершить раунд';$('rouletteMessage').textContent=e.message;}
  finally{btn.disabled=false;}
 };
})();