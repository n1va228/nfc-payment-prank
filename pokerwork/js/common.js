const $=id=>document.getElementById(id);
const fmt=n=>Number(n||0).toLocaleString('ru-RU');
const esc=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
async function getProfile(){
 if(!window.nfcClient)throw new Error('Не настроено подключение к Supabase.');
 const {data:{user},error:ue}=await nfcClient.auth.getUser();if(ue)throw ue;if(!user)return null;
 const {data,error}=await nfcClient.from('profiles').select('id,username,balance,wins,losses,games,net_profit,total_wagered,is_admin').eq('id',user.id).single();
 if(error)throw error;return data;
}
function renderHeader(p){
 const el=$('userSummary');if(el)el.innerHTML=p?`<span class="nick">${esc(p.username)} ${p.is_admin?'🛡️':''}</span><a class="profile-shortcut" href="profile.html" aria-label="Профиль">👤 Профиль</a><span class="money">${fmt(p.balance)} ₸</span>`:`<a href="index.html">Войти</a>`;
 // Ссылка на админку — только элемент интерфейса; реальные права обязательно проверяются сервером.
 document.querySelectorAll('a[href="admin.html"]').forEach(a=>a.classList.toggle('hidden',!p?.is_admin));
}
async function requirePlayer(){
 if(!window.nfcReady){location.href='index.html?config=missing';return null;}
 const p=await getProfile();if(!p){location.href='index.html';return null;}renderHeader(p);return p;
}
async function logout(){await nfcClient.auth.signOut();location.href='index.html';}
document.addEventListener('DOMContentLoaded',()=>{
 const b=$('logoutBtn');if(b)b.addEventListener('click',logout);
 if(window.nfcReady)getProfile().then(renderHeader).catch(()=>{});
});
document.addEventListener('click',e=>{document.querySelectorAll('.mobile-more[open]').forEach(d=>{if(!d.contains(e.target))d.removeAttribute('open');});});
document.addEventListener('keydown',e=>{if(e.key==='Escape')document.querySelectorAll('.mobile-more[open]').forEach(d=>d.removeAttribute('open'));});
