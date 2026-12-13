// Standalone Apps Script. No document, trigger or client-supplied upstream URL.
function doPost(e) {
  let result;
  try { result = handle_(e.postData.contents); }
  catch (_) { result = {gateway_error:"internal"}; }
  return ContentService.createTextOutput(JSON.stringify(result))
    .setMimeType(ContentService.MimeType.JSON);
}

function handle_(raw) {
  if (typeof raw !== "string" || raw.length > 420000) return {gateway_error:"size"};
  const props = PropertiesService.getScriptProperties();
  const secret = props.getProperty("GATEWAY_SECRET");
  if (!secret || secret.length < 32) return {gateway_error:"config"};
  const {ts,nonce,body,sig} = JSON.parse(raw);
  const now = Math.floor(Date.now()/1000);
  if (!Number.isSafeInteger(ts) || Math.abs(ts-now)>120 || typeof body !== "string" ||
      typeof nonce !== "string" || !/^[a-f0-9]{32}$/.test(nonce) ||
      typeof sig !== "string" || sig.length !== 44) return {gateway_error:"auth"};
  const expected = Utilities.base64Encode(Utilities.computeHmacSha256Signature(
    ts+"."+nonce+"."+body,secret,Utilities.Charset.UTF_8));
  let diff=0;
  for(let i=0;i<44;i++) diff |= expected.charCodeAt(i)^sig.charCodeAt(i);
  if(diff) return {gateway_error:"auth"};
  const q=JSON.parse(Utilities.newBlob(Utilities.base64Decode(body)).getDataAsString("UTF-8"));
  const models=(props.getProperty("ALLOWED_MODELS")||"").split(",").map(x=>x.trim());
  const lock=LockService.getScriptLock();
  if(!lock.tryLock(3000)) return {gateway_error:"busy"};
  try {
    const seen=JSON.parse(props.getProperty("RECENT_NONCES")||"[]").filter(x=>x[0]>=now-120);
    if(seen.some(x=>x[1]===nonce)) return {gateway_error:"replay"};
    if(seen.length>=100) return {gateway_error:"busy"};
    seen.push([ts,nonce]);
    props.setProperty("RECENT_NONCES",JSON.stringify(seen));
  } finally {lock.releaseLock();}
  if(q.action==="models") return catalog_(props,models);
  const allowGemini = models.includes("gemini-*") && typeof q.model==="string" && q.model.startsWith("gemini-");
  if(typeof q.model!=="string" || (!allowGemini && !models.includes(q.model)) ||
     !/^(gemini-|deepseek-)[a-zA-Z0-9._-]+$/.test(q.model)) return {gateway_error:"model"};
  const google=q.model.startsWith("gemini-");
  const key=props.getProperty(google?"GEMINI_API_KEY":"DEEPSEEK_API_KEY");
  if(!key) return {gateway_error:"config"};
  if(!Array.isArray(q.messages)||!q.messages.length||q.messages.length>64) return {gateway_error:"messages"};
  const payload={model:q.model,messages:q.messages,stream:false,max_tokens:4096};
  if(Array.isArray(q.tools) && q.tools.length) payload.tools=q.tools;
  if(!google) payload.thinking={type:"disabled"};
  const endpoint=google?"https://generativelanguage.googleapis.com/v1beta/openai/chat/completions":
    "https://api.deepseek.com/chat/completions";
  let r;
  try {
    r=UrlFetchApp.fetch(endpoint,{method:"post",contentType:"application/json",
      headers:{Authorization:"Bearer "+key},payload:JSON.stringify(payload),
      muteHttpExceptions:true,followRedirects:false,validateHttpsCertificates:true});
  } catch (_) {return {gateway_error:"network"};}
  const code=r.getResponseCode(), text=r.getContentText();
  if(code!==200) return {gateway_error:code===400 && /user location is not supported/i.test(text)?"region":"HTTP "+code};
  const data=JSON.parse(text);
  if(!data.choices || !data.choices[0] || data.choices[0].finish_reason==="length")
    return {gateway_error:"incomplete"};
  return {choices:data.choices,usage:data.usage,model:data.model};
}

function catalog_(props,allowed) {
  const key=props.getProperty("GEMINI_API_KEY");
  const ids=new Set();
  if (key) {
    let token="";
    for(let page=0;page<10;page++){
      const address="https://generativelanguage.googleapis.com/v1beta/models?pageSize=100"+
        (token?"&pageToken="+encodeURIComponent(token):"");
      const res=UrlFetchApp.fetch(address,{headers:{"x-goog-api-key":key},followRedirects:false,muteHttpExceptions:true});
      if(res.getResponseCode()!==200) return {gateway_error:"HTTP "+res.getResponseCode()};
      const data=JSON.parse(res.getContentText());
      for(const m of data.models||[]){
        const id=m.name.replace(/^models\//,"");
        if(/^gemini-[a-zA-Z0-9._-]+$/.test(id) && (m.supportedGenerationMethods||[]).includes("generateContent")
           && (allowed.includes(id)||allowed.includes("gemini-*"))) ids.add(id);
      }
      token=data.nextPageToken;
      if(!token) break;
    }
  }
  if(props.getProperty("DEEPSEEK_API_KEY"))
    for(const id of allowed) if(/^deepseek-[a-zA-Z0-9._-]+$/.test(id)) ids.add(id);
  return {models:Array.from(ids).sort()};
}
