// Standalone Apps Script. No document, trigger or client-supplied upstream URL.
function doPost(e) {
  let result;
  try { result = handle_(e.postData.contents); }
  catch (_) { result = {gateway_error:"internal"}; }
  return ContentService.createTextOutput(JSON.stringify(result))
    .setMimeType(ContentService.MimeType.JSON);
}

function handle_(raw) {
  if (typeof raw !== "string" || raw.length > 420000) return {gateway_error:"size",detail:"420000 characters maximum"};
  const props = PropertiesService.getScriptProperties();
  let envelope;
  try { envelope=JSON.parse(raw); } catch (_) {return {gateway_error:"body"};}
  if (!envelope) return {gateway_error:"body"};
  const {ts,nonce,body,sig,id="default"} = envelope;
  if (typeof id!=="string" || !/^[a-zA-Z0-9_-]{1,48}$/.test(id)) return {gateway_error:"auth"};
  let secret;
  try {
    const secrets=JSON.parse(props.getProperty("GATEWAY_SECRETS")||"{}");
    secret=Object.prototype.hasOwnProperty.call(secrets,id)?secrets[id]:id==="default"?props.getProperty("GATEWAY_SECRET"):null;
  } catch (_) {return {gateway_error:"config"};}
  if(typeof secret!=="string" || secret.length<32) return {gateway_error:"auth"};
  const now = Math.floor(Date.now()/1000);
  if (!Number.isSafeInteger(ts) || Math.abs(ts-now)>120 || typeof body !== "string" ||
      typeof nonce !== "string" || !/^[a-f0-9]{32}$/.test(nonce) ||
      typeof sig !== "string" || sig.length !== 44) return {gateway_error:"auth"};
  const expected = Utilities.base64Encode(Utilities.computeHmacSha256Signature(
    ts+"."+nonce+"."+body,secret,Utilities.Charset.UTF_8));
  let diff=0;
  for(let i=0;i<44;i++) diff |= expected.charCodeAt(i)^sig.charCodeAt(i);
  if(diff) return {gateway_error:"auth"};
  let q;
  try { q=JSON.parse(Utilities.newBlob(Utilities.base64Decode(body)).getDataAsString("UTF-8")); }
  catch (_) {return {gateway_error:"body"};}
  if(!q || typeof q!=="object") return {gateway_error:"body"};
  const models=(props.getProperty("ALLOWED_MODELS")||"").split(",").map(x=>x.trim());
  const catalog=q.action==="models";
  const google=typeof q.model==="string" && q.model.startsWith("gemini-");
  if(q.protocol!=null && !["gateway","openai"].includes(q.protocol)) return {gateway_error:"model"};
  const key=props.getProperty(google?"GEMINI_API_KEY":"DEEPSEEK_API_KEY");
  if(!catalog) {
    if(typeof q.model!=="string" || q.model.length>160 || !/^(gemini-|deepseek-)[a-zA-Z0-9._-]+$/.test(q.model)
       || !(models.includes(q.model)||google && models.includes("gemini-*"))) return {gateway_error:"model"};
    if(!key) return {gateway_error:"config"};
    if(!paired_(q.messages)) return {gateway_error:"messages",detail:"Expected 1-128 messages with paired tool calls"};
  }
  const max=Number.isInteger(q.max_tokens)?Math.min(16384,Math.max(256,q.max_tokens)):4096;
  const cache=CacheService.getScriptCache();
  const day=Math.floor(now/86400);
  const limit=Number(props.getProperty("DAILY_TOKEN_BUDGET")||0);
  if(!Number.isSafeInteger(limit)||limit<0) return {gateway_error:"config"};
  // Reserve before releasing the lock. A lost execution retains its hold until UTC rollover.
  const reserve=!catalog && limit>0 ?
    max+encodeURIComponent(JSON.stringify([q.messages,q.tools||[]])).replace(/%../g,"x").length : 0;
  let slot;
  const lock=LockService.getScriptLock();
  if(!lock.tryLock(5000)) return {gateway_error:"busy"};
  try {
    if(cache.get("n:"+nonce)) return {gateway_error:"replay",id};
    const rate="rpm:"+Math.floor(now/60);
    const count=Number(cache.get(rate)||0);
    if(count>=Number(props.getProperty("RPM")||props.getProperty("rpm")||300))
      return {gateway_error:"quota","Retry-After":60-now%60,id};
    const stats=stats_(props,day);
    if(stats.day!==day) return {gateway_error:"busy"};
    if(reserve && stats.tokens+(stats.pending||0)+reserve>limit) return {gateway_error:"budget",id};
    cache.put("n:"+nonce,"1",Math.max(180,ts-now+121));
    cache.put(rate,String(count+1),65);
    slot=stats.requests++%32;
    stats.pending=(stats.pending||0)+reserve;
    props.setProperty("DAILY_USAGE",JSON.stringify(stats));
  } finally {lock.releaseLock();}
  let result;
  try {result=catalog?catalog_(props,models,cache):complete_(q,key,google,max);}
  catch (_) {result={gateway_error:"protocol"};}
  const usage=result.usage||{};
  const valid=n=>Number.isSafeInteger(n)&&n>=0;
  const measured=valid(usage.total_tokens)&&usage.total_tokens>0 ? usage.total_tokens :
    valid(usage.prompt_tokens)&&valid(usage.completion_tokens) ? usage.prompt_tokens+usage.completion_tokens : 0;
  const rejected=[400,401,403,404,429].includes(result.status);
  const estimated=!!reserve && !measured && !rejected;
  const tokens=catalog?0:measured||(estimated?reserve:0);
  lock.waitLock(10000);
  try {
    const stats=stats_(props,day);
    // A previous day's completion must never overwrite today's ledger.
    if(stats.day===day) {
      stats.pending=Math.max(0,(stats.pending||0)-reserve);
      stats.tokens+=tokens;
      if(estimated) stats.estimated=(stats.estimated||0)+tokens;
      props.setProperty("DAILY_USAGE",JSON.stringify(stats));
    }
    props.setProperty("LOG_"+slot,JSON.stringify({ts,id,model:catalog?"catalog":q.model,tokens,estimated,code:result.gateway_error||"ok"}));
  } finally {lock.releaseLock();}
  return Object.assign({id},result);
}

function stats_(props,day) {
  const stats=JSON.parse(props.getProperty("DAILY_USAGE")||"{}");
  return stats.day>=day?stats:{day,requests:0,tokens:0};
}

function paired_(messages) {
  if(!Array.isArray(messages)||!messages.length||messages.length>128) return false;
  const pending=new Set();
  for(const m of messages) {
    if(!m || typeof m!=="object") return false;
    if(m.role==="tool") {
      if(!pending.delete(m.tool_call_id)) return false;
      continue;
    }
    if(pending.size) return false;
    if(m.tool_calls!=null) {
      if(m.role!=="assistant"||!Array.isArray(m.tool_calls)) return false;
      for(const call of m.tool_calls) {
        if(!call||typeof call.id!=="string"||!call.id||pending.has(call.id)) return false;
        pending.add(call.id);
      }
    }
  }
  return pending.size===0;
}

function complete_(q,key,google,max) {
  const payload={model:q.model,messages:q.messages,stream:false,max_tokens:max};
  if(Array.isArray(q.tools) && q.tools.length) payload.tools=q.tools;
  if(google && q.include_thoughts===true)
    payload.extra_body={google:{thinking_config:{include_thoughts:true}}};
  if(!google) payload.thinking={type:q.thinking && q.thinking.type==="enabled"?"enabled":"disabled"};
  const endpoint=google?"https://generativelanguage.googleapis.com/v1beta/openai/chat/completions":
    "https://api.deepseek.com/chat/completions";
  let r;
  try {
    r=UrlFetchApp.fetch(endpoint,{method:"post",contentType:"application/json",
      headers:{Authorization:"Bearer "+key},payload:JSON.stringify(payload),
      muteHttpExceptions:true,followRedirects:false,validateHttpsCertificates:true});
  } catch (_) {return {gateway_error:"network"};}
  const code=r.getResponseCode(), text=r.getContentText();
  if(code!==200) {
    let err={};
    try {err=JSON.parse(text).error||{};} catch (_) {}
    const detail=String(err.message||err.type||"").split(key).join("***").replace(/(?:sk-|AIza)[\w-]+/g,"***").slice(0,120);
    const reason=[400,403].includes(code)&&/user location is not supported/i.test(text)?"region":
      [401,403].includes(code)?"auth":code===429?"quota":code===404?"model":code>=500?"network":"protocol";
    return {gateway_error:reason,status:code,detail};
  }
  const data=JSON.parse(text);
  const choice=(data.choices||[])[0];
  if(!choice||!choice.message) return {gateway_error:"protocol"};
  if(!String(choice.message.content||"").trim() && !(choice.message.tool_calls||[]).length)
    return {gateway_error:"incomplete"};
  const output={choices:data.choices,usage:data.usage,model:data.model,incomplete:choice.finish_reason==="length"};
  if(google && q.include_thoughts===true) {
    const m=choice.message, extra=(m.extra_content||{}).google||{};
    const summary=m.thought_summary || m.reasoning_summary || extra.thought_summary ||
        (m.reasoning||{}).summary;
    const parts=Array.isArray(summary)?summary:[summary];
    const text=parts.map(p=>typeof p==="string"?p:p&&p.text).filter(x=>typeof x==="string").join("\n").trim();
    if(text) output.thought_summary=text.split(key).join("***").slice(0,20000);
  }
  return output;
}

function catalog_(props,allowed,cache) {
  const key=props.getProperty("GEMINI_API_KEY");
  const warnings=[],ids=new Set();
  if (key) try {
    const cacheKey="catalog:"+Utilities.base64Encode(Utilities.computeHmacSha256Signature(JSON.stringify(allowed),key,Utilities.Charset.UTF_8));
    const saved=cache.get(cacheKey);
    if(saved) for(const id of JSON.parse(saved)) ids.add(id);
    else {
    let token="";
    for(let page=0;page<10;page++){
      const address="https://generativelanguage.googleapis.com/v1beta/models?pageSize=100"+
        (token?"&pageToken="+encodeURIComponent(token):"");
      const res=UrlFetchApp.fetch(address,{headers:{"x-goog-api-key":key},followRedirects:false,muteHttpExceptions:true});
      if(res.getResponseCode()!==200) {warnings.push("gemini: HTTP "+res.getResponseCode());break;}
      const data=JSON.parse(res.getContentText());
      for(const m of data.models||[]){
        const id=m.name.replace(/^models\//,"");
        if(/^gemini-[a-zA-Z0-9._-]+$/.test(id) && (m.supportedGenerationMethods||[]).includes("generateContent")
           && (allowed.includes(id)||allowed.includes("gemini-*"))) ids.add(id);
      }
      token=data.nextPageToken;
      if(!token) break;
    }
    if(!warnings.length) cache.put(cacheKey,JSON.stringify(Array.from(ids)),600);
    }
  } catch (_) {warnings.push("gemini: network");}
  if(props.getProperty("DEEPSEEK_API_KEY"))
    for(const id of allowed) if(/^deepseek-[a-zA-Z0-9._-]+$/.test(id)) ids.add(id);
  return {models:Array.from(ids).sort(),warnings};
}
