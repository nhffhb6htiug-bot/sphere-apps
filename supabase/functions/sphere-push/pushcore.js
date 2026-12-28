// sphere-push core: delivers notifications to browser subscriptions and native Android FCM devices.
// Called only by the database (secret header). Never log message text or device tokens.
import { encryptPayload, generateVapidKeys, vapidHeader } from './webpush.js';
const te = new TextEncoder();
function sameText(a, b){ a = String(a || ''); b = String(b || ''); if (!a || a.length !== b.length) return false; let r = 0; for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i); return r === 0; }
const URGENT = new Set(['messages', 'payment', 'refund', 'dispute', 'security']);
let googleAccessToken = '';
let googleAccessTokenUntil = 0;
function b64url(bytes){
  let s=''; for(const b of new Uint8Array(bytes)) s+=String.fromCharCode(b);
  return btoa(s).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'');
}
function jsonB64url(value){ return b64url(te.encode(JSON.stringify(value))); }
async function getGoogleAccessToken(serviceAccount, doFetch){
  if(googleAccessToken && Date.now() < googleAccessTokenUntil) return googleAccessToken;
  const pem=String(serviceAccount.private_key || '').replace(/-----BEGIN PRIVATE KEY-----|-----END PRIVATE KEY-----|\s/g,'');
  if(!pem || !serviceAccount.client_email || !serviceAccount.token_uri || !serviceAccount.project_id) throw new Error('invalid Firebase service account');
  const binary=atob(pem), der=new Uint8Array(binary.length);
  for(let i=0;i<binary.length;i++) der[i]=binary.charCodeAt(i);
  const key=await crypto.subtle.importKey('pkcs8',der,{name:'RSASSA-PKCS1-v1_5',hash:'SHA-256'},false,['sign']);
  const now=Math.floor(Date.now()/1000);
  const unsigned=jsonB64url({alg:'RS256',typ:'JWT'})+'.'+jsonB64url({iss:serviceAccount.client_email,scope:'https://www.googleapis.com/auth/firebase.messaging',aud:serviceAccount.token_uri,iat:now,exp:now+3600});
  const signature=await crypto.subtle.sign('RSASSA-PKCS1-v1_5',key,te.encode(unsigned));
  const assertion=unsigned+'.'+b64url(signature);
  const form=new URLSearchParams({grant_type:'urn:ietf:params:oauth:grant-type:jwt-bearer',assertion});
  const response=await doFetch(serviceAccount.token_uri,{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:form});
  const result=await response.json().catch(()=>({}));
  if(!response.ok || !result.access_token) throw new Error('Google OAuth token request failed: '+response.status);
  googleAccessToken=result.access_token;
  googleAccessTokenUntil=Date.now()+Math.max(60,(Number(result.expires_in)||3600)-120)*1000;
  return googleAccessToken;
}
async function sendFcmToUser(db, n, doFetch, serviceAccount){
  const {data:devices,error}=await db.from('sp_fcm_tokens').select('id,token').eq('user_id',n.user_id);
  if(error) throw new Error('FCM device lookup failed');
  if(!devices || !devices.length) return {sent:0,failed:0,gone:0};
  if(!serviceAccount) return {sent:0,failed:devices.length,gone:0};
  const access=await getGoogleAccessToken(serviceAccount,doFetch);
  const isChat=n.category==='messages' && !!n.sender_id;
  let sent=0,failed=0,gone=0;
  for(const device of devices){
    try{
      const response=await doFetch('https://fcm.googleapis.com/v1/projects/'+encodeURIComponent(serviceAccount.project_id)+'/messages:send',{
        method:'POST',
        headers:{Authorization:'Bearer '+access,'Content-Type':'application/json'},
        body:JSON.stringify({message:{
          token:device.token,
          data:{id:String(n.id),title:String(n.title||'Sphere').slice(0,80),body:String(n.body||'').slice(0,300),chatWith:isChat?String(n.sender_id):''},
          android:{priority:URGENT.has(n.category)?'HIGH':'NORMAL',ttl:'86400s'}
        }})
      });
      if(response.ok){sent++;}
      else {
        const payload=await response.json().catch(()=>({}));
        const code=payload?.error?.details?.some?.(d=>d?.errorCode==='UNREGISTERED') || payload?.error?.status==='NOT_FOUND';
        if(code){gone++; await db.from('sp_fcm_tokens').delete().eq('id',device.id);}
        else {failed++; console.log('FCM send not accepted',response.status);}
      }
    }catch(e){failed++;console.log('FCM send error',String(e?.message||e).slice(0,100));}
  }
  return {sent,failed,gone};
}
// Receipt token for delivered message status (✓✓).
export async function ackToken(secret, id){
  const key = await crypto.subtle.importKey('raw', te.encode(String(secret)), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const sig = new Uint8Array(await crypto.subtle.sign('HMAC', key, te.encode('ack:' + id)));
  return Array.from(sig).map(b => b.toString(16).padStart(2, '0')).join('');
}
export async function markDelivered(db, cfg, id, token){
  if (!id || !token || !sameText(await ackToken(cfg.trigger_secret, String(id)), String(token))) return { status: 401, body: { ok: false } };
  const { data: n } = await db.from('sp_notifications').select('id,user_id,sender_id,category,created_at').eq('id', String(id)).maybeSingle();
  if (!n || n.category !== 'messages' || !n.sender_id) return { status: 200, body: { ok: true, marked: false } };
  const upTo = new Date(new Date(n.created_at).getTime() + 10000).toISOString();
  await db.from('sp_messages').update({ delivered_at: new Date().toISOString() })
    .eq('receiver_id', n.user_id).eq('sender_id', n.sender_id).is('delivered_at', null).lte('created_at', upTo);
  return { status: 200, body: { ok: true, marked: true } };
}
export async function ensureKeys(db, cfg){
  if (cfg && cfg.vapid_public && cfg.vapid_private) return cfg;
  const k = await generateVapidKeys();
  const { data, error } = await db.rpc('sp_push_internal_set_keys', { p_public: k.publicKey, p_private: k.privateJwk });
  if (error) throw new Error('keys: ' + error.message);
  return data;
}
export async function deliver(db, cfg, id, doFetch, serviceAccount){
  const { data: n } = await db.from('sp_notifications').update({ push_status: 'sending' }).eq('id', id).eq('push_status', 'pending')
    .select('id,user_id,title,body,category,sender_id').maybeSingle();
  if (!n) return { id, status: 'skipped' };
  const { data: subs } = await db.from('sp_push_subs').select('id,endpoint,p256dh,auth').eq('user_id', n.user_id);
  let webSent=0,webGone=0,webFailed=0;
  const isChat = n.category === 'messages' && !!n.sender_id;
  if(subs && subs.length){
    const payload = te.encode(JSON.stringify({ id: n.id, title: (n.title || 'Sphere').slice(0, 80), body: (n.body || '').slice(0, 300),
      category: n.category || 'general', sender_id: isChat ? n.sender_id : null, tag: isChat ? 'chat-' + n.sender_id : 'n-' + n.id,
      ack: isChat ? await ackToken(cfg.trigger_secret, n.id) : null }));
    for (const s of subs){
      try {
        const body = await encryptPayload(payload, s.p256dh, s.auth);
        const headers = { Authorization: await vapidHeader(s.endpoint, cfg.vapid_public, cfg.vapid_private, cfg.subject),
          'Content-Encoding': 'aes128gcm', 'Content-Type': 'application/octet-stream', TTL: '86400',
          Urgency: URGENT.has(n.category) ? 'high' : 'normal' };
        if (isChat) headers.Topic = ('c' + n.sender_id.replace(/-/g, '')).slice(0, 32);
        const r = await doFetch(s.endpoint, { method: 'POST', headers, body });
        try { await r.body?.cancel?.(); } catch (_e) {}
        if (r.status >= 200 && r.status < 300){ webSent++; await db.from('sp_push_subs').update({ last_ok_at: new Date().toISOString() }).eq('id', s.id); }
        else if (r.status === 404 || r.status === 410){ webGone++; await db.from('sp_push_subs').delete().eq('id', s.id); }
        else { webFailed++; console.log('push not accepted', r.status); }
      } catch (e){ webFailed++; console.log('push error', String(e && e.message || e).slice(0, 100)); }
    }
  }
  let fcm={sent:0,failed:0,gone:0};
  try { fcm=await sendFcmToUser(db,n,doFetch,serviceAccount); }
  catch(e){ fcm.failed++; console.log('FCM delivery error',String(e?.message||e).slice(0,100)); }
  const sent=webSent+fcm.sent, failed=webFailed+fcm.failed, gone=webGone+fcm.gone;
  const status=sent?'sent':((webGone+fcm.gone)>0 && !failed?'no_device':((subs?.length||0)===0 && fcm.failed===0?'no_device':'failed'));
  await db.from('sp_notifications').update({ push_status: status }).eq('id', n.id);
  return {id,status,sent,gone,failed};
}
export async function handle(req, db, doFetch, firebaseServiceAccount){
  if (req.method === 'OPTIONS') return { status: 200, body: { ok: true } };
  if (req.method !== 'POST') return { status: 405, body: { ok: false } };
  let input = {}; try { input = await req.json(); } catch (_e) {}
  const { data: cfg0, error } = await db.rpc('sp_push_internal_config');
  if (error || !cfg0) return { status: 500, body: { ok: false, error: 'not configured' } };
  if (input.action === 'delivered') return await markDelivered(db, cfg0, input.id, input.token);
  if (input.action === 'init'){ const cfg = await ensureKeys(db, cfg0); return { status: 200, body: { ok: true, publicKey: cfg.vapid_public } }; }
  if (!sameText(req.headers.get('x-sphere-push'), cfg0.trigger_secret)) return { status: 401, body: { ok: false } };
  const cfg = await ensureKeys(db, cfg0);
  let ids = [];
  if (input.id) ids = [String(input.id)];
  else if (input.sweep){
    const { data } = await db.from('sp_notifications').select('id').eq('push_status', 'pending')
      .lt('created_at', new Date(Date.now() - 60000).toISOString()).gt('created_at', new Date(Date.now() - 86400000).toISOString()).limit(50);
    ids = (data || []).map(r => r.id);
  }
  const results = [];
  for (const id of ids) results.push(await deliver(db, cfg, id, doFetch, firebaseServiceAccount));
  return { status: 200, body: { ok: true, results: results.map(r => ({ status: r.status, sent: r.sent || 0 })) } };
}
