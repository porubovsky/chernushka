const crypto=require('node:crypto'), assert=require('node:assert/strict'), vm=require('node:vm');
const props={GATEWAY_SECRET:'x'.repeat(48),GEMINI_API_KEY:'fake-g',DEEPSEEK_API_KEY:'fake-d',ALLOWED_MODELS:'gemini-test,deepseek-flash'};
const b64=b=>Buffer.from(b).toString('base64');
const sign=s=>crypto.createHmac('sha256',props.GATEWAY_SECRET).update(s).digest();
let calls=0, last,code=200,reply={choices:[{message:{content:'Ответ'},finish_reason:'stop'}]};
const cache=new Map();const api={CacheService:{getScriptCache:()=>({get:k=>cache.get(k),put:(k,v)=>cache.set(k,v)})},
 Utilities:{base64Encode:b64,base64Decode:s=>Buffer.from(s,'base64'),newBlob:b=>({getDataAsString:()=>b.toString()}),Charset:{UTF_8:'UTF-8'},computeHmacSha256Signature:(s,k)=>{return crypto.createHmac("sha256",k).update(s).digest()}},
 PropertiesService:{getScriptProperties:()=>({getProperty:k=>props[k],setProperty:(k,v)=>props[k]=v})},
 LockService:{getScriptLock:()=>({tryLock:()=>true,waitLock(){},releaseLock(){}})},
 UrlFetchApp:{fetch:(url,opt)=>{calls++;last={url,opt};return {getResponseCode:()=>code,getContentText:()=>JSON.stringify(reply)}}},
 ContentService:{MimeType:{JSON:1},createTextOutput:t=>({setMimeType:()=>JSON.parse(t)})}
};
vm.runInNewContext(require('fs').readFileSync(__dirname+'/Code.gs','utf8'),api);
const run=x=>api.doPost({postData:{contents:JSON.stringify(x)}});
function envelope(model='gemini-test',age=0){
 const ts=Math.floor(Date.now()/1000)-age,nonce=crypto.randomBytes(16).toString('hex');
 const body=b64(JSON.stringify({model,messages:[{role:'user',content:'Привет'}],url:'https://example.invalid'}));
 return {ts,nonce,body,sig:b64(sign(ts+'.'+nonce+'.'+body))};
}
const x=process.argv[2]?JSON.parse(require('fs').readFileSync(process.argv[2])):envelope();
assert.equal(run({...x,body:x.body+'x'}).gateway_error,'auth');
assert.equal(run(envelope(undefined,180)).gateway_error,'auth');
assert.equal(run(envelope('other')).gateway_error,'model');
assert.equal(calls,0);
assert.equal(run(x).choices[0].message.content,'Ответ');
assert.equal(last.url,'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions');
assert.equal(last.opt.headers.Authorization,'Bearer fake-g');
assert.equal(run(x).gateway_error,'replay');
assert.equal(calls,1);
assert.ok(run(envelope('deepseek-flash')).choices);
assert.equal(last.url,'https://api.deepseek.com/chat/completions');
assert.equal(last.opt.headers.Authorization,'Bearer fake-d');
const command = JSON.parse(require('fs').readFileSync(__dirname+'/../Shared/deepseek-tools.json','utf8')).find(t=>t.name==='run_command');
const tools=[{type:'function',function:{name:command.name,description:command.description,parameters:command.input_schema}}];
function sendTools(messages) {
 const e=envelope();
 e.body=b64(JSON.stringify({model:'gemini-test',messages,tools}));
 e.sig=b64(sign(e.ts+'.'+e.nonce+'.'+e.body));
 return run(e).choices[0].message;
}
const messages=[{role:'user',content:'Run tests'}];
const call={id:'test1',type:'function',function:{name:'run_command',arguments:JSON.stringify({program:'printf',arguments:['ok']})}};
reply={choices:[{message:{role:'assistant',tool_calls:[call]},finish_reason:'tool_calls'}]};
const step=sendTools(messages);
assert.deepEqual(step.tool_calls,[call]);
assert.deepEqual(JSON.parse(last.opt.payload).tools,tools);
messages.push(step,{role:'tool',tool_call_id:call.id,content:'exit 0 ok'});
reply={choices:[{message:{role:'assistant',content:'ok'},finish_reason:'stop'}]};
assert.equal(sendTools(messages).content,'ok');
assert.deepEqual(JSON.parse(last.opt.payload).messages,messages);
console.log('PASS signed Gateway command and result round trip (mock)');
code=400;reply={error:'User location is not supported for the API use.'};
assert.equal(run(envelope()).gateway_error,'region');
code=429;assert.equal(run(envelope()).gateway_error,'quota');
console.log('PASS signatures, stale, tamper, replay, model allowlist, both upstreams, region, 429');
function catalog() {
 const x=envelope();
 x.body=b64(JSON.stringify({action:'models'}));
 x.sig=b64(sign(x.ts+'.'+x.nonce+'.'+x.body));
 return run(x);
}
api.UrlFetchApp.fetch=(url,options)=>{
 assert.ok(url.startsWith('https://generativelanguage.googleapis.com/v1beta/models?'));
 assert.equal(options.headers['x-goog-api-key'],'fake-g');
 const page2=url.includes('pageToken=next');
 return {getResponseCode:()=>200,getContentText:()=>JSON.stringify({
 models:page2?[{name:'models/gemini-test',supportedGenerationMethods:['generateContent']}]:
 [{name:'models/gemini-alt',supportedGenerationMethods:['generateContent']},
  {name:'models/gemini-embed',supportedGenerationMethods:['embedContent']}],
 nextPageToken:page2?undefined:'next'})};
};
assert.equal(catalog().models.join(','),'deepseek-flash,gemini-test');
props.ALLOWED_MODELS='gemini-*';
assert.equal(catalog().models.join(','),'gemini-alt,gemini-test');
console.log('PASS signed models, pagination, allowlist, wildcard, excluded embedding');
props.ALLOWED_MODELS='gemini-*,deepseek-flash';
props.RECENT_NONCES='{';
props.GEMINI_API_KEY='replaced';
api.UrlFetchApp.fetch=()=>({getResponseCode:()=>401});
const partial=catalog();
assert.equal(partial.models.join(','),'deepseek-flash');
assert.equal(partial.warnings[0],'gemini: HTTP 401');
api.UrlFetchApp.fetch=(url,opt)=>{last={url,opt};return {getResponseCode:()=>code,getContentText:()=>JSON.stringify(reply)}};
code=200;
reply={choices:[{message:{content:'part'},finish_reason:'length'}],usage:{total_tokens:5}};
for(let i=0;i<150;i++) assert.equal(run(envelope()).incomplete,true);
function send(q,e=envelope(),id,key=props.GATEWAY_SECRET) {
 e.id=id;
 e.body=b64(JSON.stringify({model:'gemini-test',messages:[{role:'user',content:'hi'}],...q}));
 e.sig=b64(crypto.createHmac('sha256',key).update(e.ts+'.'+e.nonce+'.'+e.body).digest());
 return run(e);
}
reply.choices[0].message.reasoning_summary=[{type:"summary_text",text:"Summary one"}];
assert.equal(send({include_thoughts:true}).thought_summary,"Summary one");
assert.equal(JSON.parse(last.opt.payload).extra_body.google.thinking_config.include_thoughts,true);
delete reply.choices[0].message.reasoning_summary;
reply.choices[0].message.extra_content={google:{thought_signature:"opaque"}};
assert.equal(send({include_thoughts:true}).thought_summary,undefined);
assert.equal(send({}).thought_summary,undefined);
console.log("PASS Gemini public summary and opaque signature isolation");
const history=Array.from({length:35},(_,i)=>[{role:'assistant',tool_calls:[{id:String(i)}]},{role:'tool',tool_call_id:String(i),content:'a'}]).flat();
assert.equal(send({messages:history,max_tokens:7000}).choices[0].message.content,'part');
assert.equal(JSON.parse(last.opt.payload).max_tokens,7000);
const e=envelope();
assert.equal(send({messages:history.slice(1)},e).gateway_error,'messages');
assert.equal(send({protocol:'unknown'},e).gateway_error,'model');
assert.equal(send({model:'other'},e).gateway_error,'model');
assert.equal(send({},e).incomplete,true);
props.RPM='1';assert.equal(run(envelope()).gateway_error,'quota');delete props.RPM;
props.DAILY_TOKEN_BUDGET='1';assert.equal(run(envelope()).gateway_error,'budget');delete props.DAILY_TOKEN_BUDGET;
code=401;reply={error:{message:'bad replaced'}};
const rejected=send({});
assert.equal(rejected.status,401);assert.equal(rejected.gateway_error,'auth');assert.ok(!rejected.detail.includes('replaced'));
props.GATEWAY_SECRETS=JSON.stringify({mac:'z'.repeat(48)});
assert.equal(send({},envelope(),'mac','z'.repeat(48)).id,'mac');
assert.equal(send({},envelope(),'mac').gateway_error,'auth');
console.log('PASS Gateway v2 bursts, partial catalog, tools, truncation, quotas, errors and device secrets');
code=200;
reply={choices:[{message:{content:'931',reasoning_summary:'Summary'},finish_reason:'stop'}],
       usage:{total_tokens:12}};
const neon=send({model:'gemini-4-neon',include_thoughts:true,messages:[
    {role:'user',content:'Запомни код 931'},{role:'assistant',content:'Принято'},{role:'user',content:'Код?'}]});
const forwarded=JSON.parse(last.opt.payload);
assert.equal(forwarded.model,'gemini-4-neon');
assert.equal(forwarded.messages.length,3);
assert.equal(forwarded.messages[0].content,'Запомни код 931');
assert.equal(neon.thought_summary,'Summary');
assert.equal(neon.choices[0].message.content,'931');
assert.ok(!Object.entries(props).filter(([k])=>k.startsWith('LOG_')).some(([,v])=>v.includes('Запомни')));
console.log('PASS Neon signed history and summary; audit log contains no prompt');
delete props.DAILY_USAGE;
props.DAILY_TOKEN_BUDGET='400';
const small={max_tokens:256,include_thoughts:true};
const fetchBefore=api.UrlFetchApp.fetch;
let nested,held;
api.UrlFetchApp.fetch=(...args)=>{
 api.UrlFetchApp.fetch=fetchBefore;
 held=JSON.parse(props.DAILY_USAGE).pending;
 nested=send(small);
 return fetchBefore(...args);
};
reply={choices:[{message:{content:'ok',reasoning_content:'private'},finish_reason:'stop'}],
 usage:{prompt_tokens:7,completion_tokens:2}};
assert.equal(send(small).thought_summary,undefined);
assert.equal(nested.gateway_error,'budget');
assert.ok(held>256 && held<400);
const ledger=()=>JSON.parse(props.DAILY_USAGE);
assert.equal(ledger().tokens,9);
assert.equal(ledger().pending,0);
delete reply.usage;
code=429;
assert.equal(send(small).gateway_error,'quota');
assert.equal(ledger().tokens,9);
code=200;
assert.ok(send(small).choices);
assert.equal(ledger().estimated,held);
assert.equal(ledger().tokens,held+9);
assert.equal(send(small).gateway_error,'budget');
props.DAILY_TOKEN_BUDGET='1000';
const tomorrow={day:ledger().day+1,tokens:1,requests:1,pending:0};
api.UrlFetchApp.fetch=(...args)=>{
 props.DAILY_USAGE=JSON.stringify(tomorrow);
 return fetchBefore(...args);
};
assert.ok(send(small).choices);
assert.deepEqual(ledger(),tomorrow);
console.log('PASS concurrent reservation, missing usage, rejected requests, UTC rollover and public summaries only');
