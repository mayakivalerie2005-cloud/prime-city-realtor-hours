// PRIME CITY purchase agreement delivery via the existing Discord bot.
// Required Supabase Edge Function secrets: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, DISCORD_BOT_TOKEN.
// Deploy as: prime-city-agreement-delivery
import { createClient } from "npm:@supabase/supabase-js@2";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, apikey, content-type, x-client-info","Access-Control-Allow-Methods":"POST, OPTIONS"};
const reply=(status:number,body:Record<string,unknown>)=>new Response(JSON.stringify(body),{status,headers:{...cors,"Content-Type":"application/json"}});
Deno.serve(async(req)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
 if(req.method!=="POST")return reply(405,{error:"POST required"});
 const url=Deno.env.get("SUPABASE_URL"),key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),bot=Deno.env.get("DISCORD_BOT_TOKEN");
 const auth=req.headers.get("Authorization")||"";
 const jwt=auth.replace(/^Bearer\s+/i,"");
 if(!url||!key||!bot||!jwt)return reply(503,{error:"Server configuration or staff session is missing."});
 const db=createClient(url,key,{auth:{persistSession:false,autoRefreshToken:false},global:{headers:{Authorization:`Bearer ${jwt}`}}});
 const adminDb=createClient(url,key,{auth:{persistSession:false,autoRefreshToken:false}});
 const {data:userData,error:userError}=await db.auth.getUser(jwt);
 if(userError||!userData.user)return reply(401,{error:"Please sign in again."});
 const {data:role,error:roleError}=await db.rpc("current_user_role");
 if(roleError||!["admin","agent"].includes(role))return reply(403,{error:"PRIME CITY staff access is required."});
 const form=await req.formData();
 const action=String(form.get("action")||"send");
 const file=form.get("file");
 if(!(file instanceof File)||file.size<1||file.size>20*1024*1024||file.type!=="application/pdf")
   return reply(400,{error:"Upload a PDF file no larger than 20 MB."});
 let propertyId="",channelId="",deliveryId="",documentName="";
 if(action==="send"){
  propertyId=String(form.get("property_id")||"");
  channelId=String(form.get("channel_id")||"").trim();
  documentName=String(form.get("document_name")||"Purchase Agreement").trim().slice(0,180);
  if(!propertyId||!/^\d{17,20}$/.test(channelId))return reply(400,{error:"A property and valid Discord ticket channel ID are required."});
  const {data:property,error}=await adminDb.from("properties").select("id,property_ref,status").eq("id",propertyId).single();
  if(error||!property||String(property.status).toLowerCase()!=="active"){const diagnostic={property_id_received:propertyId,lookup_error:error?.message||null,lookup_code:error?.code||null,property_found:!!property,property_status:property?.status??null};return reply(404,{error:"Active property lookup failed — "+JSON.stringify(diagnostic),diagnostic});}
 }else if(action==="complete"){
  deliveryId=String(form.get("delivery_id")||"");
  if(!deliveryId)return reply(400,{error:"Agreement delivery ID is required."});
  const {data:delivery,error}=await adminDb.from("property_agreement_deliveries").select("id,property_id,ticket_channel_id,status").eq("id",deliveryId).single();
  if(error||!delivery||delivery.status!=="awaiting_signature")return reply(404,{error:"Agreement is not awaiting a signed copy."});
  propertyId=delivery.property_id;channelId=delivery.ticket_channel_id;
 }else return reply(400,{error:"Unknown action."});
 const payload=new FormData();
 payload.append("files[0]",file,file.name||"purchase-agreement.pdf");
 payload.append("payload_json",JSON.stringify({content:action==="send"?"📄 **PRIME CITY — Purchase Agreement**\nPlease review the attached agreement, sign it and return the completed PDF in this ticket.": "✅ **PRIME CITY — Signed Purchase Agreement Received**\nThe signed agreement has been uploaded and recorded.",allowed_mentions:{parse:[]}}));
 const discord=await fetch(`https://discord.com/api/v10/channels/${channelId}/messages`,{method:"POST",headers:{Authorization:`Bot ${bot}`},body:payload});
 if(!discord.ok){const detail=(await discord.text()).slice(0,1200);return reply(502,{error:"Discord could not deliver the PDF. Check the bot's access to this ticket and attachment permissions.",detail});}
 const message=await discord.json();
 const attachment=message.attachments?.[0]?.url;
 if(!attachment)return reply(502,{error:"Discord accepted the message but did not return an attachment URL."});
 if(action==="send"){
  const {data:delivery,error}=await adminDb.from("property_agreement_deliveries").insert({property_id:propertyId,ticket_channel_id:channelId,document_name:documentName,draft_attachment_url:attachment,status:"awaiting_signature",sent_by:userData.user.id}).select("id,property_id,document_name,status,sent_at,draft_attachment_url").single();
  if(error)return reply(500,{error:"PDF was sent, but delivery tracking could not be saved.",detail:error.message});
  await adminDb.from("property_documents").insert({property_id:propertyId,document_name:documentName,document_url:attachment,document_type:"Purchase agreement",uploaded_by:userData.user.id});
  return reply(200,{success:true,delivery});
 }
 const {data:updated,error:updateError}=await adminDb.from("property_agreement_deliveries").update({signed_attachment_url:attachment,status:"signed_completed",completed_by:userData.user.id,completed_at:new Date().toISOString()}).eq("id",deliveryId).eq("status","awaiting_signature").select("id,status,signed_attachment_url,completed_at").single();
 if(updateError||!updated)return reply(500,{error:"Signed PDF was sent, but completion status could not be saved.",detail:updateError?.message});
 await db.from("property_documents").insert({property_id:propertyId,document_name:"Signed "+(String(form.get("document_name")||"Purchase Agreement")),document_url:attachment,document_type:"Purchase agreement",uploaded_by:userData.user.id});
 return reply(200,{success:true,delivery:updated});
});