import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const encoder = new TextEncoder();
function json(body: unknown, status=200) {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}
function hex(bytes: Uint8Array) {
  return Array.from(bytes, b => b.toString(16).padStart(2,"0")).join("");
}
async function hmac(secret: string, value: string) {
  const key = await crypto.subtle.importKey("raw",encoder.encode(secret),{name:"HMAC",hash:"SHA-256"},false,["sign"]);
  return hex(new Uint8Array(await crypto.subtle.sign("HMAC",key,encoder.encode(value))));
}
function equal(a: string,b: string) {
  if (a.length!==b.length) return false;
  let mismatch=0; for(let i=0;i<a.length;i++) mismatch|=a.charCodeAt(i)^b.charCodeAt(i);
  return mismatch===0;
}
function statusLabel(value: string) {
  const labels: Record<string,string> = {
    pending:"imepokelewa",confirmed:"imethibitishwa",preparing:"kinaandaliwa",
    ready:"kiko tayari",assigned:"kimepangiwa msafirishaji",picked_up:"kimechukuliwa",
    in_transit:"kiko njiani",delivered:"kimefikishwa",failed:"delivery imekwama",
    returned:"kimerudishwa",cancelled:"kimeghairiwa",completed:"imekamilika",
  };
  return labels[value] || value.replace(/_/g," ");
}

const supabaseUrl=Deno.env.get("SUPABASE_URL") || "";
const serviceKey=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
const senderHashSecret=Deno.env.get("WHATSAPP_SENDER_HASH_SECRET") || "";
const workerSecret=Deno.env.get("WHATSAPP_NOTIFICATION_WORKER_SECRET") || "";
const graphVersion=Deno.env.get("META_GRAPH_API_VERSION") || "v27.0";
const admin=supabaseUrl && serviceKey ? createClient(supabaseUrl,serviceKey,{auth:{persistSession:false,autoRefreshToken:false}}) : null;

Deno.serve(async (req: Request) => {
  if(req.method!=="POST") return json({error:"method_not_allowed"},405);
  if(!workerSecret || !senderHashSecret || !admin || !/^v[0-9]+\.[0-9]+$/.test(graphVersion)) {
    return json({error:"notification_worker_not_configured"},503);
  }
  const supplied=req.headers.get("x-whatsapp-worker-secret") || "";
  if(!equal(supplied,workerSecret)) return json({error:"unauthorized"},401);

  // If a previous worker died after starting the Meta request, do not resend:
  // Meta may already have accepted it. Close it for merchant/manual delivery review.
  const reconciled=await admin.rpc("whatsapp_reconcile_stale_customer_notification_sends",{p_older_than:"15 minutes"});
  if(reconciled.error) {
    console.error("notification_stale_send_reconciliation_failed",reconciled.error.message);
    return json({error:"stale_send_reconciliation_failed"},500);
  }

  const body=await req.json().catch(()=>({}));
  const batchSize=Number.isInteger(body?.limit) ? Math.max(1,Math.min(50,body.limit)) : 20;
  const claimed=await admin.rpc("whatsapp_claim_customer_notification_events",{p_limit:batchSize});
  if(claimed.error) {
    console.error("notification_claim_failed",claimed.error.message);
    return json({error:"claim_failed"},500);
  }
  const rows=Array.isArray(claimed.data) ? claimed.data : [];
  const totals={claimed:rows.length,sent:0,suppressed:0,retried:0,failed:0};

  for(const row of rows) {
    const finish=async(outcome:string,errorCode?:string) => {
      const result=await admin.rpc("whatsapp_finish_customer_notification_event",{
        p_event_id:row.event_id,p_claim_token:row.claim_token,p_outcome:outcome,p_error_code:errorCode || null,
      });
      if(result.error) {
        console.error("notification_finish_failed",result.error.message);
        return false;
      }
      if(result.data?.success!==true) {
        console.error("notification_finish_not_applied",String(result.data?.reason || "unknown"));
        return false;
      }
      return true;
    };
    try {
      if(!row.customer_phone || !row.phone_number_id || !row.template_name || !row.template_language) {
        await finish("failed","missing_delivery_context"); totals.failed++; continue;
      }
      const senderHash=await hmac(senderHashSecret,String(row.customer_phone));
      const preference=await admin.rpc("whatsapp_get_customer_order_notification_preferences",{
        p_shop_id:row.shop_id,p_sender_hash:senderHash,
      });
      if(preference.error) throw new Error("preference_lookup_failed");
      if(preference.data?.order_updates_enabled!==true) {
        await finish("suppressed","customer_not_opted_in"); totals.suppressed++; continue;
      }

      const connection=await admin.rpc("whatsapp_get_meta_webhook_connection",{p_phone_number_id:row.phone_number_id});
      if(connection.error || !connection.data?.token) throw new Error("active_connection_unavailable");
      const token=String(connection.data.token);
      const sendGate=await admin.rpc("whatsapp_mark_customer_notification_send_started",{
        p_event_id:row.event_id,p_claim_token:row.claim_token,
      });
      if(sendGate.error || sendGate.data?.success!==true) throw new Error("notification_send_claim_lost");
      const response=await fetch("https://graph.facebook.com/"+graphVersion+"/"+row.phone_number_id+"/messages",{
        method:"POST",
        headers:{"Authorization":"Bearer "+token,"Content-Type":"application/json"},
        body:JSON.stringify({
          messaging_product:"whatsapp",
          recipient_type:"individual",
          to:String(row.customer_phone),
          type:"template",
          template:{
            name:String(row.template_name),
            language:{code:String(row.template_language)},
            components:[{type:"body",parameters:[
              {type:"text",text:String(row.order_reference).slice(0,80)},
              {type:"text",text:statusLabel(String(row.new_status)).slice(0,80)},
            ]}],
          },
        }),
      });
      if(!response.ok) {
        const detail=await response.text().catch(()=> "");
        console.error("meta_template_send_failed",response.status,detail.slice(0,300));
        if(response.status===429) {
          await finish("retry","meta_transient_429"); totals.retried++;
        } else if(response.status>=500) {
          await finish("failed","delivery_outcome_unknown"); totals.failed++;
        } else {
          await finish("failed","meta_rejected_"+response.status); totals.failed++;
        }
        continue;
      }
      if(await finish("sent")) totals.sent++;
      else totals.failed++;
    } catch(error) {
      const message=error instanceof Error ? error.message : "unknown_error";
      if(message==="notification_send_claim_lost") {
        totals.failed++;
      } else if(message==="active_connection_unavailable" || message==="preference_lookup_failed" || message==="notification_send_claim_lost") {
        await finish("retry",message);
        totals.retried++;
      } else {
        await finish("failed","delivery_outcome_unknown");
        totals.failed++;
      }
    }
  }
  return json({success:true,...totals});
});
