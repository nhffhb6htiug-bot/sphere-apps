import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
Deno.serve(async(req)=>{
  if(req.method==="OPTIONS") return new Response("ok",{headers:cors});
  if(req.method!=="POST") return new Response(JSON.stringify({ok:false}),{status:405,headers:{...cors,"Content-Type":"application/json"}});
  try{
    const auth=req.headers.get("Authorization")||"";
    const jwt=auth.replace(/^Bearer\s+/i,"");
    if(!jwt) return new Response(JSON.stringify({ok:false}),{status:401,headers:{...cors,"Content-Type":"application/json"}});
    const url=Deno.env.get("SUPABASE_URL")!;
    const key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const admin=createClient(url,key,{auth:{persistSession:false}});
    const {data:{user},error:authError}=await admin.auth.getUser(jwt);
    if(authError||!user) return new Response(JSON.stringify({ok:false}),{status:401,headers:{...cors,"Content-Type":"application/json"}});
    const body=await req.json();
    const token=String(body?.token||"").trim();
    if(token.length<80||token.length>4096) return new Response(JSON.stringify({ok:false,error:"invalid token"}),{status:400,headers:{...cors,"Content-Type":"application/json"}});
    const {error}=await admin.from("sp_fcm_tokens").upsert({user_id:user.id,token,platform:"android",updated_at:new Date().toISOString()},{onConflict:"token"});
    if(error) throw error;
    const {data:prefRow,error:prefReadError}=await admin.from("sp_notification_prefs").select("prefs").eq("user_id",user.id).maybeSingle();
    if(prefReadError) throw prefReadError;
    const mergedPrefs={...(prefRow?.prefs||{}),push:true};
    const {error:prefWriteError}=await admin.from("sp_notification_prefs").upsert({user_id:user.id,prefs:mergedPrefs,updated_at:new Date().toISOString()},{onConflict:"user_id"});
    if(prefWriteError) throw prefWriteError;
    return new Response(JSON.stringify({ok:true}),{status:200,headers:{...cors,"Content-Type":"application/json"}});
  }catch(e){
    console.error("sphere-fcm-register failed",String(e?.message||e).slice(0,120));
    return new Response(JSON.stringify({ok:false}),{status:500,headers:{...cors,"Content-Type":"application/json"}});
  }
});
