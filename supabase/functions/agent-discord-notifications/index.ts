// PRIME CITY agent/payroll Discord notification dispatcher.
// Required secrets: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, DISCORD_BOT_TOKEN,
// PRIME_CITY_NOTIFICATION_CHANNEL_ID.
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
Deno.serve(async(req)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
 if(req.method!=="POST")return Response.json({error:"Method not allowed"},{status:405,headers:cors});
 const url=Deno.env.get("SUPABASE_URL"),key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),token=Deno.env.get("DISCORD_BOT_TOKEN"),channel=Deno.env.get("PRIME_CITY_NOTIFICATION_CHANNEL_ID");
 if(!url||!key||!token||!channel)return Response.json({error:"Missing server-side Discord/Supabase secrets."},{status:500,headers:cors});
 const base=url.replace(/\/$/,""),headers={apikey:key,Authorization:"Bearer "+key,"Content-Type":"application/json"};
 // Attach the management channel ID to queued management messages without exposing it to clients.
 const pendingRes=await fetch(base+"/rest/v1/agent_discord_notifications?status=in.(pending,failed)&attempts=lt.5&select=id,event_key,recipient_type,recipient_discord_id,message_content,attempts&order=created_at.asc&limit=100",{headers});
 if(!pendingRes.ok)return Response.json({error:"Could not load queued notifications.",detail:await pendingRes.text()},{status:502,headers:cors});
 const pending=await pendingRes.json();let sent=0,failed=0;
 for(const item of pending){
  try{
   const target=item.recipient_type==="management"?channel:item.recipient_discord_id;
   let channelId=target;
   if(item.recipient_type==="agent"){
    const dm=await fetch("https://discord.com/api/v10/users/@me/channels",{method:"POST",headers:{Authorization:"Bot "+token,"Content-Type":"application/json"},body:JSON.stringify({recipient_id:target})});
    if(!dm.ok)throw new Error("Discord DM channel error "+dm.status+": "+(await dm.text()).slice(0,1000));
    channelId=(await dm.json()).id;
   }
   const response=await fetch("https://discord.com/api/v10/channels/"+channelId+"/messages",{method:"POST",headers:{Authorization:"Bot "+token,"Content-Type":"application/json"},body:JSON.stringify({content:item.message_content,allowed_mentions:{parse:[]}})});
   if(!response.ok)throw new Error("Discord message error "+response.status+": "+(await response.text()).slice(0,1000));
   const patch=await fetch(base+"/rest/v1/agent_discord_notifications?id=eq."+item.id,{method:"PATCH",headers:{...headers,Prefer:"return=minimal"},body:JSON.stringify({status:"sent",sent_at:new Date().toISOString(),attempts:item.attempts+1,last_error:null})});
   if(!patch.ok)throw new Error("Could not mark notification sent: "+await patch.text());
   sent++;
  }catch(error){
   const detail=String(error instanceof Error?error.message:error).slice(0,1800);
   await fetch(base+"/rest/v1/agent_discord_notifications?id=eq."+item.id,{method:"PATCH",headers:{...headers,Prefer:"return=minimal"},body:JSON.stringify({status:"failed",attempts:item.attempts+1,last_error:detail})});
   failed++;
  }
 }
 return Response.json({processed:pending.length,sent,failed},{headers:cors});
});
