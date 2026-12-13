const crypto=require('node:crypto'), assert=require('node:assert/strict'), vm=require('node:vm');
const props={GATEWAY_SECRET:'x'.repeat(48),GEMINI_API_KEY:'fake-g',DEEPSEEK_API_KEY:'fake-d',ALLOWED_MODELS:'gemini-test,deepseek-flash'};
const b64=b=>Buffer.from(b).toString('base64');
const sign=s=>crypto.createHmac('sha256',props.GATEWAY_SECRET).update(s).digest();
let calls=0, last,code=200,reply={choices:[{message:{content:'Ответ'},finish_reason:'stop'}]};
const api={
 Utilities:{base64Encode:b64,base64Decode:s=>Buffer.from(s,'base64'),newBlob:b=>({getDataAsString:()=>b.toString()}),Charset:{UTF_8:'UTF-8'},computeHmacSha256Signature:(s,k)=>{assert.equal(k,props.GATEWAY_SECRET);return sign(s)}},
 PropertiesService:{getScriptProperties:()=>({getProperty:k=>props[k],setProperty:(k,v)=>props[k]=v})},
 LockService:{getScriptLock:()=>({tryLock:()=>true,releaseLock(){}})},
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
code=429;assert.equal(run(envelope()).gateway_error,'HTTP 429');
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
