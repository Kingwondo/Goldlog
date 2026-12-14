/* 골드노트 클라우드: 회원 로그인 + 기기 간 동기화 (Supabase)
   - 회원 데이터는 gn_data 표에 (user_id, store, k, v)로 저장. RLS로 본인 것만 읽고 씀.
   - 사진은 비공개 보관함 gn-photos/<회원id>/<사진id>.
   - enc/dec 는 암호화 선택 시 교체되는 자리(지금은 그대로 저장). */
(()=>{
const C=window.GN_CONFIG||{};
if(!C.url||!C.key||!window.supabase){window.GNC={on:false};return}
const sb=window.supabase.createClient(C.url,C.key,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}});
const STORE='main',W=window.localStorage;
let uid=null,timer=null,busy=false,lastSeen='',onStatus=()=>{};
const VIEW=(()=>{const v=new URLSearchParams(location.search).get('view');return v&&/^[0-9a-f-]{36}$/.test(v)?v:null})();
const who=()=>VIEW||uid,QK='gnc:pending'+(VIEW?':'+VIEW:'');let EDIT=false;const BASE={};const VKEYS=['qinv','qsales','qbuys','qords','qset','qstone','qsaved','qprice'];
const sid=()=>(VIEW?'v':'m')+who().replace(/-/g,'').slice(0,12);
const pre=()=>'gn:'+sid()+':';
const enc=async v=>v,dec=async v=>v;
const pend=()=>{try{return JSON.parse(W.getItem(QK)||'{}')}catch(e){return{}}};
const savePend=p=>{try{W.setItem(QK,JSON.stringify(p))}catch(e){}};
function status(s){onStatus(s)}
function push(cur,k,v){if(!uid||(VIEW&&(!EDIT||!VKEYS.includes(k)))||cur!==sid())return;const p=pend();p[k]=1;savePend(p);clearTimeout(timer);timer=setTimeout(flush,700)}
async function flush(){
 if(!uid||(VIEW&&!EDIT)||busy)return;const p=pend(),keys=Object.keys(p);if(!keys.length)return;busy=true;
 try{const now=new Date().toISOString(),rows=[];
  for(const k of keys){const v=W.getItem(pre()+k);if(v==null||(VIEW&&BASE[k]===v))continue;rows.push({user_id:who(),store:STORE,k,v:await enc(v),updated_at:now})}
  if(rows.length){const{error}=await sb.from('gn_data').upsert(rows,{onConflict:'user_id,store,k'});if(error)throw error;lastSeen=now;if(VIEW)rows.forEach(r=>BASE[r.k]=W.getItem(pre()+r.k))}
  const q=pend();keys.forEach(k=>delete q[k]);savePend(q);status(navigator.onLine===false?'off':'ok');
 }catch(e){status('wait')}finally{busy=false}
 if(Object.keys(pend()).length)timer=setTimeout(flush,5000);
}
async function pull(){
 const{data,error}=await sb.from('gn_data').select('k,v,updated_at').eq('user_id',who()).eq('store',STORE);if(error)throw error;
 const p=VIEW?{}:pend();
 for(const r of data){if(p[r.k])continue;try{const v=await dec(r.v);W.setItem(pre()+r.k,v);if(VIEW)BASE[r.k]=v}catch(e){}if(r.updated_at>lastSeen)lastSeen=r.updated_at}
 return data.length;
}
async function newest(){const{data}=await sb.from('gn_data').select('updated_at').eq('user_id',who()).eq('store',STORE).order('updated_at',{ascending:false}).limit(1);return data&&data[0]?data[0].updated_at:''}
/* 사진 */
const ppath=k=>who()+'/'+encodeURIComponent(String(k).split(':').slice(1).join(':'));
async function photoPut(k,blob){if(!uid||(VIEW&&!EDIT))return;try{await sb.storage.from('gn-photos').upload(ppath(k),blob,{upsert:true,contentType:blob.type||'image/jpeg'})}catch(e){}}
async function photoGet(k){if(!uid)return null;try{const{data,error}=await sb.storage.from('gn-photos').download(ppath(k));return error?null:data}catch(e){return null}}
async function photoDel(k){if(!uid||(VIEW&&!EDIT))return;try{await sb.storage.from('gn-photos').remove([ppath(k)])}catch(e){}}
/* 로그인 */
async function session(){const{data}=await sb.auth.getSession();return data.session}
async function me(id){const{data}=await sb.from('gn_members').select('*').eq('user_id',id).maybeSingle();return data}
async function begin(user){
 uid=user.id;
 if(VIEW){
  if(!(await isAdmin()))return{blocked:'notadmin'};
  const m=await me(VIEW);const a=(await sb.from('gn_access').select('*').eq('member',VIEW).eq('status','approved').order('id',{ascending:false}).limit(1)).data;
  if(!m||!a||!a[0]||(a[0].expires_at&&new Date(a[0].expires_at)<new Date()))return{blocked:'noview'};
  const p=pre();Object.keys(W).filter(k=>k.startsWith(p)).forEach(k=>W.removeItem(k));
  EDIT=!!a[0].can_edit;W.removeItem(QK);
  try{await pull()}catch(e){return{blocked:'noview'}}
  return{sid:sid(),shop:m.shop||m.email,view:{email:m.email,edit:EDIT}};
 }
 const m=await me(uid).catch(()=>null);
 if(m&&m.banned)return{blocked:'ban'};
 if(m&&m.until&&new Date(m.until)<new Date())return{blocked:'exp',until:m.until};
 if(Object.keys(pend()).length)await flush();
 let n=0;try{n=await pull()}catch(e){status('wait')}
 const shop=(m&&m.shop)||(user.user_metadata&&user.user_metadata.shop)||'우리 매장';
 return{sid:sid(),shop,fresh:n===0,until:m&&m.until};
}
async function isAdmin(){const{data}=await sb.from('gn_admins').select('user_id').eq('user_id',uid).maybeSingle();return !!data}
async function signOut(){
 try{await flush()}catch(e){}
 const p=pre();Object.keys(W).filter(k=>k.startsWith(p)).forEach(k=>W.removeItem(k));W.removeItem(QK);
 try{indexedDB.deleteDatabase('goldnote-photos')}catch(e){}
 await sb.auth.signOut();uid=null;
}
document.addEventListener('visibilitychange',async()=>{
 if(document.visibilityState==='hidden'){flush();return}
 if(!uid||Object.keys(pend()).length)return;
 try{const n=await newest();if(n&&lastSeen&&n>lastSeen)location.reload()}catch(e){}
});
addEventListener('online',()=>flush());
window.GNC={on:true,sb,VIEW,session,begin,signOut,isAdmin,
 myAccess:()=>sb.from('gn_access').select('*').eq('member',uid).in('status',['pending','approved']).order('id',{ascending:false}),
 answer:(id,ok)=>sb.rpc('gn_answer_access',{p_id:id,p_ok:ok}),
 revoke:id=>sb.rpc('gn_revoke_access',{p_id:id}),
 audit:()=>sb.from('gn_audit').select('k,at').eq('member',uid).order('at',{ascending:false}).limit(5),
push,flush,photoPut,photoGet,photoDel,
 onStatus:f=>{onStatus=f},
 signIn:(email,password)=>sb.auth.signInWithPassword({email,password}),
 signUp:(email,password,shop,phone)=>sb.auth.signUp({email,password,options:{data:{shop,phone},emailRedirectTo:location.origin+location.pathname}}),
 reset:email=>sb.auth.resetPasswordForEmail(email,{redirectTo:location.origin+location.pathname}),
 findEmail:phone=>sb.rpc('gn_find_email',{p_phone:phone}),
 setPw:password=>sb.auth.updateUser({password}),
 onRecovery:f=>sb.auth.onAuthStateChange(ev=>{if(ev==='PASSWORD_RECOVERY')f()})};
})();
