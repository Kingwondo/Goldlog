/* 골드로그 클라우드 v2: 매장 단위 장부 + 사장·직원 계정 + 기기 간 동기화 (Supabase)
   - 장부는 gn_sdata(store_id, k, v). RLS로 그 매장 사장·직원만 읽고 씀.
   - 같은 매장 여러 사람이 동시에 고치면, 목록(id 있는 항목)은 항목 단위로 합침.
   - 사진은 비공개 보관함 gn-photos/<매장id>/<사진id>. */
(()=>{
const C=window.GN_CONFIG||{};
if(!C.url||!C.key||!window.supabase){window.GNC={on:false};return}
const sb=window.supabase.createClient(C.url,C.key,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}});
const W=window.localStorage;
let uid=null,store=null,role=null,timer=null,busy=false,lastSeen='',onStatus=()=>{},onMerged=()=>{};
const VIEW=(()=>{const v=new URLSearchParams(location.search).get('view');return v&&/^[0-9a-f-]{36}$/.test(v)?v:null})();
let EDIT=false;
const DKEYS=['qinv','qsales','qbuys','qords','qset','qstone','qsaved','qprice','qbcut','qcust','qvend','qvled','qxled','qcat','qopen','qsurv','qevt'];  // 매장 장부로 같이 쓰는 값
const sid=()=>(VIEW?'v':'s')+store.replace(/-/g,'').slice(0,12);
const pre=()=>'gn:'+sid()+':';
const QK=()=>'gnc:pending:'+sid(),BK=()=>'gnc:base:'+sid();
const jget=(k,d)=>{try{return JSON.parse(W.getItem(k)||'null')??d}catch(e){return d}};
const pend=()=>jget(QK(),{}),savePend=p=>{try{W.setItem(QK(),JSON.stringify(p))}catch(e){}};
const base=()=>jget(BK(),{}),saveBase=b=>{try{W.setItem(BK(),JSON.stringify(b))}catch(e){}};
/* 서버에서 온 장부 글자에 HTML 태그가 섞여 있으면 태그로 동작 못 하게 '<'만 전각 '＜'로 바꿈 (JSON의 \\u003c 표기 포함) */
const safe=v=>typeof v==='string'?v.replace(/(?<!\\)((?:\\\\)*)\\u003c(?=[a-z\/!?\\])/gi,'$1＜').replace(/<(?=[a-z\/!?\\])/gi,'＜'):v;
function status(s){onStatus(s)}
function push(cur,k,v){if(!uid||!store||cur!==sid()||!DKEYS.includes(k)||(VIEW&&!EDIT))return;const p=pend();p[k]=1;savePend(p);clearTimeout(timer);timer=setTimeout(flush,700)}
/* 3방향 합치기: 마지막으로 맞춘 값(b), 내 값(l), 서버 값(r) */
function merge3(b,l,r){
 let B,L,R;try{B=JSON.parse(b||'null');L=JSON.parse(l);R=JSON.parse(r)}catch(e){return l}
 const isList=x=>Array.isArray(x)&&x.every(o=>o&&typeof o==='object'&&o.id!=null);
 if(!isList(L)||!isList(R))return l;
 const bm=new Map((isList(B)?B:[]).map(o=>[String(o.id),JSON.stringify(o)])),lm=new Map(L.map(o=>[String(o.id),o]));
 const out=[],seen=new Set();
 for(const o of R){const id=String(o.id);seen.add(id);
  if(bm.has(id)&&!lm.has(id))continue;                       // 내가 지운 것
  const mine=lm.get(id);out.push(mine&&JSON.stringify(mine)!==bm.get(id)?mine:o)}   // 내가 고친 건 내 것, 아니면 서버 것
 for(const o of L){const id=String(o.id);if(!seen.has(id)&&!bm.has(id))out.push(o)}  // 내가 새로 넣은 것
 return JSON.stringify(out);
}
async function saveKey(k,b){  // 한 항목 저장: 서버 값이 그사이 바뀌었으면 다시 합쳐서 저장 (최대 4번)
 let merged=false;
 for(let i=0;i<4;i++){
  let v=W.getItem(pre()+k);if(v==null)return merged;
  const{data:r,error:e1}=await sb.from('gn_sdata').select('v,updated_at').eq('store_id',store).eq('k',k).maybeSingle();if(e1)throw e1;if(r)r.v=safe(r.v);
  if(r&&r.v!==b[k]&&r.v!==v){const m=merge3(b[k],v,r.v);if(m!==v){v=m;W.setItem(pre()+k,v);merged=true}}
  if(r&&r.v===v){b[k]=v;return merged}
  const now=new Date().toISOString();
  if(!r){const{error}=await sb.from('gn_sdata').insert({store_id:store,k,v,updated_at:now});if(!error){b[k]=v;lastSeen=now;return merged}if(String(error.code)!=='23505')throw error;continue}
  const{data:u,error}=await sb.from('gn_sdata').update({v,updated_at:now}).eq('store_id',store).eq('k',k).eq('updated_at',r.updated_at).select('k');
  if(error)throw error;if(u&&u.length){b[k]=v;lastSeen=now;return merged}
 }
 throw new Error('busy');
}
async function flush(){
 if(!uid||!store||(VIEW&&!EDIT)||busy)return;const p=pend(),keys=Object.keys(p);if(!keys.length)return;busy=true;let merged=false;
 try{const b=base();
  for(const k of keys){if(await saveKey(k,b))merged=true;saveBase(b);const q=pend();delete q[k];savePend(q)}
  status(navigator.onLine===false?'off':'ok');
 }catch(e){status('wait')}finally{busy=false}
 if(Object.keys(pend()).length)timer=setTimeout(flush,merged?300:5000);
 if(merged)onMerged();
}
async function pull(){
 const{data,error}=await sb.from('gn_sdata').select('k,v,updated_at').eq('store_id',store);if(error)throw error;
 const p=pend(),b=base();
 for(const r of data){if(r.updated_at>lastSeen)lastSeen=r.updated_at;r.v=safe(r.v);if(p[r.k])continue;try{W.setItem(pre()+r.k,r.v);b[r.k]=r.v}catch(e){}}
 saveBase(b);return data.length;
}
async function newest(){const{data}=await sb.from('gn_sdata').select('updated_at').eq('store_id',store).order('updated_at',{ascending:false}).limit(1);return data&&data[0]?data[0].updated_at:''}
/* 사진 */
const ppath=k=>store+'/'+encodeURIComponent(String(k).split(':').slice(1).join(':'));
async function photoPut(k,blob){if(!uid||!store||(VIEW&&!EDIT))return;try{await sb.storage.from('gn-photos').upload(ppath(k),blob,{upsert:true,contentType:blob.type||'image/jpeg'})}catch(e){}}
async function photoGet(k){if(!uid||!store)return null;try{const{data,error}=await sb.storage.from('gn-photos').download(ppath(k));return error?null:data}catch(e){return null}}
async function photoDel(k){if(!uid||!store||(VIEW&&!EDIT))return;try{await sb.storage.from('gn-photos').remove([ppath(k)])}catch(e){}}
/* 로그인 */
async function session(){const{data}=await sb.auth.getSession();return data.session}
async function isAdmin(){const{data}=await sb.from('gn_admins').select('user_id').eq('user_id',uid).maybeSingle();return !!data}
async function begin(user){
 uid=user.id;
 if(VIEW){
  if(!(await isAdmin()))return{blocked:'notadmin'};
  const{data:st}=await sb.from('gn_store').select('*').eq('id',VIEW).maybeSingle();
  const{data:a}=await sb.from('gn_req').select('*').eq('store_id',VIEW).eq('status','approved').order('id',{ascending:false}).limit(1);
  if(!st||!a||!a[0])return{blocked:'noview'};
  store=VIEW;EDIT=!!a[0].can_edit;
  const p=pre();Object.keys(W).filter(k=>k.startsWith(p)).forEach(k=>W.removeItem(k));W.removeItem(QK());W.removeItem(BK());
  try{await pull()}catch(e){return{blocked:'noview'}}
  return{sid:sid(),shop:st.name,view:{edit:EDIT}};
 }
 const{data:me}=await sb.from('gn_staff').select('store_id,role').eq('user_id',uid).maybeSingle();
 if(!me)return{blocked:'nostore'};
 if(me.role==='pending')return{blocked:'pending'};
 store=me.store_id;role=me.role;
 const{data:st}=await sb.from('gn_store').select('*').eq('id',store).maybeSingle();
 if(st&&st.approved===false)return{blocked:'wait'};
 if(st&&st.banned)return{blocked:'ban'};
 if(st&&st.until&&new Date(st.until)<new Date())return{blocked:'exp',until:st.until};
 if(Object.keys(pend()).length)await flush();
 let n=0;try{n=await pull()}catch(e){status('wait')}
 return{sid:sid(),shop:(st&&st.name)||'우리 매장',role,fresh:n===0,until:st&&st.until};
}
async function signOut(){
 try{await flush()}catch(e){}
 if(store){const p=pre();Object.keys(W).filter(k=>k.startsWith(p)).forEach(k=>W.removeItem(k));W.removeItem(QK());W.removeItem(BK())}
 try{indexedDB.deleteDatabase('goldnote-photos')}catch(e){}
 await sb.auth.signOut();uid=null;store=null;
}
const typing=()=>{const a=document.activeElement;return a&&/^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName)||!!document.querySelector('.sheet:not([hidden])')};
async function check(){if(!uid||!store||document.visibilityState!=='visible'||Object.keys(pend()).length||typing())return;
 try{const n=await newest();if(n&&lastSeen&&n>lastSeen)location.reload()}catch(e){}}
document.addEventListener('visibilitychange',()=>{if(document.visibilityState==='hidden')flush();else check()});
setInterval(check,30000);
addEventListener('online',()=>flush());
window.GNC={on:true,sb,VIEW,session,begin,signOut,isAdmin,push,flush,photoPut,photoGet,photoDel,merge3,
 role:()=>role,store:()=>store,
 price:()=>sb.from('gn_price').select('*').eq('id','kgx').maybeSingle(),
 onStatus:f=>{onStatus=f},onMerged:f=>{onMerged=f},
 myReq:()=>sb.from('gn_req').select('*').eq('store_id',store).in('status',['pending','approved']).order('id',{ascending:false}),
 answer:(id,ok)=>sb.rpc('gn_answer_req',{p_id:id,p_ok:ok}),
 revoke:id=>sb.rpc('gn_revoke_req',{p_id:id}),
 audit:()=>sb.from('gn_log').select('k,at').eq('store_id',store).eq('kind','admin_edit').order('at',{ascending:false}).limit(5),
 staff:()=>sb.from('gn_staff').select('user_id,role,email,name,joined_at').eq('store_id',store).order('joined_at'),
 invite:()=>sb.rpc('gn_owner_invite'),
 setName:(u,n)=>sb.rpc('gn_set_name',{p_user:u,p_name:n}),
 approve:(u,ok)=>sb.rpc('gn_owner_approve',{p_user:u,p_ok:ok}),
 removeStaff:u=>sb.rpc('gn_owner_remove_staff',{p_user:u}),
 transfer:u=>sb.rpc('gn_owner_transfer',{p_user:u}),
 leave:()=>sb.rpc('gn_leave'),
 recheck:async pw=>{const{data}=await sb.auth.getUser();return sb.auth.signInWithPassword({email:data.user.email,password:pw})},
 signIn:(email,password)=>sb.auth.signInWithPassword({email,password}),
 signUp:(email,password,meta)=>sb.auth.signUp({email,password,options:{data:meta,emailRedirectTo:location.origin+location.pathname}}),
 nameFree:n=>sb.rpc('gn_name_free',{p_name:n}),
 codeOk:c=>sb.rpc('gn_code_ok',{p_code:c}),
 resend:email=>sb.auth.resend({type:'signup',email,options:{emailRedirectTo:location.origin+location.pathname}}),
 reset:email=>sb.auth.resetPasswordForEmail(email,{redirectTo:location.origin+location.pathname}),
 findEmail:phone=>sb.rpc('gn_find_email',{p_phone:phone}),
 setPw:password=>sb.auth.updateUser({password}),
 onRecovery:f=>sb.auth.onAuthStateChange(ev=>{if(ev==='PASSWORD_RECOVERY')f()})};
})();
