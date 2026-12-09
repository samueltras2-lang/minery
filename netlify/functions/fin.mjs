const PROJECT='https://zscjpcawzrrncesjwfsu.supabase.co';
const COOKIE='minery_learn';
const headers={'Content-Type':'application/json; charset=utf-8','Cache-Control':'no-store','X-Content-Type-Options':'nosniff','Vary':'Cookie, Origin'};
const reply=(statusCode,data,cookie)=>({statusCode,headers:{...headers,...(cookie?{'Set-Cookie':cookie}:{})},body:JSON.stringify(data)});
const EMAIL=/^[^\s@]{1,64}@[^\s@]{1,190}\.[^\s@]{2,}$/;
export function createFinHandler({env=process.env,fetcher=fetch}={}){
 return async event=>{
  const origin=env.MINERY_BUSINESS_ORIGIN,base=env.SUPABASE_URL?.replace(/\/$/,'');
  const configured=env.MINERY_BUSINESS_ENABLED==='true'&&base===PROJECT&&Boolean(env.SUPABASE_SERVICE_ROLE_KEY)&&Boolean(origin&&/^https:\/\/[^/]+$/.test(origin));
  if(!configured)return reply(503,{error:'Las cuentas aún no están activas.',code:'NOT_CONFIGURED'});
  if(!['GET','POST'].includes(event.httpMethod))return reply(405,{error:'Método no permitido.'});
  const requestHeaders=Object.fromEntries(Object.entries(event.headers||{}).map(([k,v])=>[k.toLowerCase(),v]));
  const setCookie=(token,age)=>`${COOKIE}=${encodeURIComponent(token)}; HttpOnly; Secure; SameSite=Strict; Path=/.netlify/functions/fin; Max-Age=${age}`;
  let action='state',payload={};
  if(event.httpMethod==='POST'){
   if(requestHeaders.origin!==origin)return reply(403,{error:'Origen no permitido.'});
   if(!/^application\/json(?:;|$)/i.test(requestHeaders['content-type']||'')||event.isBase64Encoded||typeof event.body!=='string'||Buffer.byteLength(event.body)>1000000)return reply(400,{error:'Solicitud no válida o demasiado grande.'});
   try{const b=JSON.parse(event.body);action=b.action;payload=b.payload??{};if(!['signup','login','logout','save'].includes(action)||!payload||typeof payload!=='object'||Array.isArray(payload))throw Error()}catch{return reply(400,{error:'Solicitud no válida.'})}
  }
  const call=async(path,body,token)=>{
   const res=await fetcher(base+path,{method:body?'POST':'GET',headers:{'Content-Type':'application/json',apikey:env.SUPABASE_SERVICE_ROLE_KEY,Authorization:'Bearer '+(token||env.SUPABASE_SERVICE_ROLE_KEY)},...(body?{body:JSON.stringify(body)}:{}),signal:AbortSignal.timeout(20000)});
   let data;try{data=await res.json()}catch{data={}}return {res,data};
  };
  const login=async(email,password)=>{
   const {res,data}=await call('/auth/v1/token?grant_type=password',{email,password});
   if(!res.ok||typeof data.access_token!=='string'||data.user?.app_metadata?.learner!==true)return null;
   return setCookie(data.access_token,Math.min(3600,Number(data.expires_in)||3600));
  };
  try{
   if(action==='signup'||action==='login'){
    const {email,password,website}=payload;
    if(typeof email!=='string'||!EMAIL.test(email.trim())||email.length>254||typeof password!=='string'||password.length>72)return reply(400,{error:'Escribe un correo válido y una contraseña.'});
    if(action==='signup'){
     if(website)return reply(200,{ok:true});
     if(password.length<8)return reply(400,{error:'La contraseña debe tener al menos 8 caracteres.'});
     const {res,data}=await call('/auth/v1/admin/users',{email:email.trim().toLowerCase(),password,email_confirm:true,app_metadata:{learner:true}});
     if(!res.ok){const exists=res.status===422||/already|registered|exists/i.test(JSON.stringify(data));return reply(exists?409:res.status===429?429:400,{error:exists?'Ese correo ya tiene cuenta. Usa «Entrar».':'No se pudo crear la cuenta. Revisa los datos.'})}
    }
    const cookie=await login(email.trim().toLowerCase(),password);
    if(!cookie)return reply(401,{error:'No fue posible iniciar sesión. Revisa tus datos.'});
    return reply(200,{ok:true},cookie);
   }
   if(action==='logout')return reply(200,{ok:true},setCookie('',0));
   let token;try{token=decodeURIComponent((requestHeaders.cookie||'').split(';').map(s=>s.trim()).find(s=>s.startsWith(COOKIE+'='))?.slice(COOKIE.length+1)||'')}catch{}
   if(!token)return reply(401,{error:'Inicia sesión para guardar tu progreso.'});
   const auth=await call('/auth/v1/user',null,token);
   if(!auth.res.ok||typeof auth.data.id!=='string'||auth.data.app_metadata?.learner!==true)return reply(401,{error:'La sesión venció. Inicia sesión nuevamente.'},setCookie('',0));
   if(action==='save'){
    const {res}=await call('/rest/v1/rpc/minery_learn_save',{p_user:auth.data.id,p_progress:payload.progress,p_tx:payload.tx});
    return res.ok?reply(200,{ok:true}):reply(400,{error:'No se pudo guardar. Revisa los datos.'});
   }
   const {res,data}=await call('/rest/v1/rpc/minery_learn_state',{p_user:auth.data.id});
   if(!res.ok)return reply(503,{error:'No se pudo leer tu progreso.'});
   return reply(200,{email:auth.data.email,progress:data.progress,tx:data.tx});
  }catch{return reply(503,{error:'No se pudo contactar el servidor. Intenta de nuevo.'})}
 };
}
export const handler=createFinHandler();
