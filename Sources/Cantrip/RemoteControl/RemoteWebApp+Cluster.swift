import Foundation

/// How the browser page stays connected when another device takes over a cluster (design section 12.5): it makes a key
/// of its own, signs in with it, and goes on with the device that coordinates now, without a reload. Mirrors
/// clusterClient.ts and CantripClusterFollower.swift. Without a cluster every request goes out as before.
extension RemoteControlServer {
    static let webAppClusterScript = #"""
    // d: home (this page's origin), fetch, crypto, load, save, token, name, offered, moved; now and settle for tests.
    function clusterFollower(d){
      const now=d.now||Date.now,settle=d.settle??1500,encoder=new TextEncoder();
      const base64=bytes=>btoa(String.fromCharCode(...new Uint8Array(bytes)));
      const text=(kind,fields)=>[`cantrip-cluster/${kind}/v1`,...fields.map(([key,value])=>`${key}=${value}`)].join("\n");
      const sign=async(key,value)=>base64(await d.crypto.subtle.sign({name:"ECDSA",hash:"SHA-256"},key,encoder.encode(value)));
      const plain=name=>String(name).replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu," ").replace(/\s+/g," ").trim().slice(0,64)||"Browser";
      const refused=(code,message)=>Object.assign(new Error(message),{code});
      const passes=new Map(),signing=new Map(),leaders=new Map();
      let saved=null,lost=false,digest="",asked=-Infinity,search=null,enrolling=null;
      const ready=Promise.resolve().then(()=>d.load()).then(value=>{saved=value||null},()=>{});
      function keep(next){saved=next;if(!next){passes.clear();leaders.clear();lost=false}return Promise.resolve(d.save(next)).catch(()=>{})}
      // Only https, or this machine itself: a member's address comes from another device, and what goes there proves who this is.
      function origin(value){try{const url=new URL(value);return url.protocol==="https:"||(url.protocol==="http:"&&url.hostname==="127.0.0.1")?url.origin:""}catch{return ""}}
      const base=id=>id===saved?.home?d.home:saved?.members.find(member=>member.id===id)?.url||"";
      async function call(at,path,body,bearer){
        const response=await d.fetch(at+path,{method:"POST",cache:"no-store",signal:AbortSignal.timeout(5000),body:JSON.stringify(body),
          headers:{"Content-Type":"application/json",...(bearer?{Authorization:`Bearer ${bearer}`}:{})}});
        const json=await response.json().catch(()=>null);
        if(response.ok&&json)return json;
        if(!json?.error)throw new TypeError(`The device doesn't answer (HTTP ${response.status}).`);
        throw refused(json.code||([401,404].includes(response.status)?"no-cluster":"refused"),json.error)}
      async function enroll(){
        const token=d.token(),c=await call(d.home,"/api/v1/clients/challenge",{},token);
        // The key can't be read out of this browser, not by this page either.
        const pair=await d.crypto.subtle.generateKey({name:"ECDSA",namedCurve:"P-256"},false,["sign","verify"]);
        const publicKey=base64(await d.crypto.subtle.exportKey("raw",pair.publicKey)),name=plain(d.name),kind="browser";
        const signature=await sign(pair.privateKey,text("client-enroll",[["cluster",c.cluster],["member",c.member],["name",name],["kind",kind],["key",publicKey],["challenge",c.challenge]]));
        const e=await call(d.home,"/api/v1/clients",{name,kind,publicKey,challenge:c.challenge,signature},token);
        if(token!==d.token()||saved)return;
        saved={client:e.client,key:pair.privateKey,cluster:e.cluster,home:e.member,main:e.main===true,epoch:0,at:e.member,members:[],knows:{epoch:0,revoked:[],keys:{}}};
        const mine=saved;
        try{await signIn(e.member)}catch(error){if(saved===mine)saved=null;throw error}
        if(saved===mine)await keep(saved)}
      const bytes=value=>Uint8Array.from(atob(value),c=>c.charCodeAt(0));
      // Ed25519 is a device's key; 65 bytes are a phone's P-256 key, which approves.
      async function verified(key,signature,kindOf,fields){
        if(!key||fields.some(([,value])=>/[\r\n]/.test(value)))return false;
        try{
          const raw=bytes(key),kind=raw.length===65?{name:"ECDSA",namedCurve:"P-256",hash:"SHA-256"}:{name:"Ed25519"};
          return await d.crypto.subtle.verify(kind,await d.crypto.subtle.importKey("raw",raw,kind,false,["verify"]),bytes(signature),encoder.encode(text(kindOf,fields)))}
        catch{return false}}
      // Who coordinates said who may (`knows`). Any other member needs a grant since then, signed by one of those.
      async function trusts(s,id,proof){
        if(id===s.at)return true;
        const gone=new Set(s.knows.revoked.map(r=>r.publicKey)),keys=new Map(Object.entries(s.knows.keys).filter(([,key])=>!gone.has(key)));
        if(keys.has(id))return true;
        const steps=Array.isArray(proof)&&proof.every(step=>Array.isArray(step?.grant?.roles))?proof:[];
        for(const {grant:g,approver:a} of steps.slice(0,256)){
          if(!g.roles.includes("coordinator")||gone.has(g.publicKey)||!(g.epoch>=s.knows.epoch))continue;
          let signer=keys.get(g.signerId);
          if(String(g.signerId).startsWith("client:")&&a?.id===g.signerId&&!gone.has(a.publicKey)
            &&await verified(keys.get(a.signerId),a.signature,"approver",[["id",a.id],["name",a.name],["key",a.publicKey],["nonce",a.nonce],["signer",a.signerId]]))signer=a.publicKey;
          const fields=[["cluster",s.cluster],["device",g.deviceId],["key",g.publicKey],["roles",[...g.roles].sort().join(",")],["epoch",g.epoch],["signer",g.signerId]];
          if(await verified(signer,g.signature,"role-grant",fields))keys.set(g.deviceId,g.publicKey)}
        return keys.has(id)}
      function readKnows(k){
        if(!Number.isSafeInteger(k?.epoch)||!Array.isArray(k.revoked)||typeof k.keys!=="object"||!k.keys)return null;
        return{epoch:k.epoch,revoked:k.revoked.filter(r=>typeof r?.publicKey==="string").map(r=>({deviceId:String(r.deviceId),publicKey:r.publicKey})),
          keys:Object.fromEntries(Object.entries(k.keys).filter(([,key])=>typeof key==="string").slice(0,64))}}
      function signIn(id){
        if(!signing.has(id))signing.set(id,signInNow(id).finally(()=>signing.delete(id)));
        return signing.get(id)}
      async function signInNow(id){
        const s=saved,at=base(id);leaders.delete(id);
        if(!at)throw new TypeError("No address of that device is known.");
        const c=await call(at,"/api/v1/clients/challenge",{});
        if(c.cluster!==s.cluster||c.member!==id)throw refused(id===s.home?"no-cluster":"elsewhere","That address belongs to another device now.");
        const signature=await sign(s.key,text("client-session",[["cluster",s.cluster],["member",id],["client",s.client],["challenge",c.challenge]]));
        const r=await call(at,"/api/v1/clients/session",{client:s.client,challenge:c.challenge,signature});
        const believed=await trusts(s,id,r.proof);
        if(saved!==s)throw new TypeError("The pairing changed.");
        passes.set(id,{pass:String(r.pass),until:now()+Math.max(0,Number(r.seconds)-60)*1000});
        const members=(Array.isArray(r.members)?r.members:[]).slice(0,32).filter(m=>typeof m?.id==="string"&&typeof m.name==="string").map(m=>({id:m.id,name:plain(m.name),url:origin(m.url)}));
        const epoch=Number(r.epoch),knows=r.leads===true?readKnows(r.knows):null;
        if(believed&&Number.isSafeInteger(epoch)){
          if(knows)leaders.set(id,{epoch,members,knows});
          // An older coordinator knows less than this page does.
          const next={...s,...(members.length?{members}:{}),...(knows&&id===s.at?{knows}:{})};
          if(epoch>=s.epoch&&JSON.stringify(next)!==JSON.stringify(s))keep(Object.assign(s,next))}
        if(id===s.at){digest=String(r.digest||"");notice(`${r.epoch};${r.leader}`)}}
      async function pass(id){
        if(!(passes.get(id)?.until>now()))await signIn(id);
        return passes.get(id)?.pass}
      function notice(rank){
        const s=saved,[epoch,leader,list]=String(rank||"").split(";");
        if(!s?.main)return;
        if(list&&list!==digest)signIn(s.at).catch(()=>{});
        if(!leader||!(Number(epoch)>=s.epoch)||(leader===s.at&&Number(epoch)===s.epoch))return;
        if(leader===s.at){s.epoch=Number(epoch);keep(s)}else findLeader()}
      function findLeader(){
        if(!saved?.main)return Promise.resolve(false);
        lost=true;search=search||look().catch(()=>false).finally(()=>{search=null});
        return search}
      // Asks every device at once and goes on with the newest that says it coordinates itself. One that is gone may take
      // long to not answer: once one coordinates, the others have a moment to say they do since later.
      const led=id=>leaders.get(id)?.epoch??-1;
      async function look(){
        const s=saved;if(!s?.main)return false;
        const known=JSON.stringify(s.members),ids=[...new Set([s.at,...s.members.map(member=>member.id)])].filter(base);
        const all=Promise.allSettled(ids.map(signIn));
        const any=Promise.any(ids.map(async id=>{await signIn(id);if(!(led(id)>=s.epoch))throw new Error("doesn't coordinate")})).then(()=>new Promise(resolve=>setTimeout(resolve,settle)),()=>all);
        await Promise.race([all,any]);
        if(saved!==s)return false;
        const best=ids.filter(id=>led(id)>=s.epoch).sort((a,b)=>led(b)-led(a))[0];
        // The device in use may only now have said where the next one is.
        if(best===undefined)return JSON.stringify(s.members)!==known?look():false;
        const moved=best!==s.at,{epoch,members,knows}=leaders.get(best);lost=false;keep(Object.assign(s,{epoch,at:best,knows,...(members.length?{members}:{})}));
        if(moved)d.moved(device());
        return moved}
      function device(){return saved&&saved.at!==saved.home?saved.members.find(member=>member.id===saved.at)?.name||saved.at:null}
      async function attempt(path,options){
        for(let again=false;;again=true){
          const id=saved.at,bearer=await pass(id),headers={...options.headers,Authorization:`Bearer ${bearer}`};
          const response=await d.fetch((id===saved?.home?"":base(id))+path,{...options,headers});
          // The device restarted, which forgets every pass. Nothing was done with this request.
          if(response.status===401&&!again&&saved){passes.delete(id);continue}
          return response}}
      const gone=response=>[502,503,504].includes(response.status);
      // `fetch` for this page's own paths. A read is made again on the device that took over; a change isn't, because
      // the old device may have made it.
      async function request(path,options={}){
        await ready;
        if(!saved)return d.fetch(path,options);
        const read=!options.method||options.method==="GET";
        if(lost)await findLeader();
        let response,failure;
        try{response=await attempt(path,options);if(response.headers.get("X-Cantrip-Coordinator"))notice(response.headers.get("X-Cantrip-Coordinator"))}catch(error){failure=error}
        if(failure?.code&&(failure.code==="revoked"||(saved?.at===saved?.home&&["no-cluster","unknown-client"].includes(failure.code)))){
          // Removed, or the device this page paired with is in no cluster any more: the token decides again, there only.
          const away=device()!==null;asked=failure.code==="revoked"?now():-Infinity;await keep(null);
          if(away)d.moved(null);
          return d.fetch(path,options)}
        if(!saved)return d.fetch(path,options);
        if(response&&!gone(response))return response;
        // Stopped by the page itself: a poll that ran out of time still means that somebody should look.
        if(failure&&options.signal?.aborted){if(!path.includes("/events"))findLeader();throw failure}
        if(await findLeader()&&read)return attempt(path,options);
        if(response)return response;
        throw failure}
      return{ready,request,device,findLeader,
        offered(on){
          if(!on||saved||enrolling||!d.crypto?.subtle||now()-asked<600000)return;
          asked=now();enrolling=ready.then(()=>saved?undefined:enroll()).catch(()=>{}).finally(()=>{enrolling=null})},
        settled:async()=>{await enrolling;await search},
        forget(){asked=-Infinity;return saved?keep(null):Promise.resolve()},
        get saved(){return saved}}}
    // One record: this page's key and place in the cluster. The key is stored as the browser's own key object.
    function clusterStore(name){
      const open=()=>new Promise((resolve,reject)=>{const r=indexedDB.open("cantrip-cluster",1);r.onupgradeneeded=()=>r.result.createObjectStore("pairing");r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(r.error)});
      const run=async(mode,work)=>{const db=await open();try{return await new Promise((resolve,reject)=>{const t=db.transaction("pairing",mode),r=work(t.objectStore("pairing"));t.oncomplete=()=>resolve(r.result);t.onerror=t.onabort=()=>reject(t.error)})}finally{db.close()}};
      return{load:()=>run("readonly",s=>s.get(name)),save:value=>run("readwrite",s=>value?s.put(value,name):s.delete(name))}}
    function browserName(agent){
      const app=/Edg\//.test(agent)?"Edge":/Firefox\//.test(agent)?"Firefox":/Chrome\/|CriOS\//.test(agent)?"Chrome":/Safari\//.test(agent)?"Safari":"Browser";
      const on=/iPhone/.test(agent)?"iPhone":/iPad/.test(agent)?"iPad":/Android/.test(agent)?"Android":/Macintosh/.test(agent)?"Mac":/Windows/.test(agent)?"Windows":/Linux/.test(agent)?"Linux":"";
      return on?`${app} on ${on}`:app}
    // Keeps the page itself for a reload while the device it came from is away. Only in a cluster.
    function keepPage(on){
      const workers=navigator.serviceWorker;if(!workers)return;
      if(on)workers.register("/remote-page.js").catch(()=>{});
      else workers.getRegistration("/").then(kept=>kept?.unregister()).then(()=>caches.delete("cantrip-page")).catch(()=>{})}
    const cluster=clusterFollower({home:location.origin,fetch:(path,options)=>fetch(path,options),crypto:window.crypto,...clusterStore("remote"),
      token:()=>token,name:browserName(navigator.userAgent),moved:clusterMoved});
    // Everything kept to ask "has it changed since?" was another device's: read it whole once.
    function clusterMoved(){
      revalidatedReads.clear();sseLastIDs.clear();for(const id of historyCache.keys())forceFullResync.add(id);
      stopWebSSE();connection(document.documentElement.dataset.cantripConnected==="true");refresh()}
    function clusterListed(listed){
      if(listed.clusterClients===true&&!cluster.saved){cluster.offered(true);cluster.settled().then(()=>{if(cluster.saved?.main)keepPage(true)})}}
    function clusterForget(){if(cluster.saved){keepPage(false);cluster.forget()}}
    """#

    /// The worker behind `keepPage`. The network comes first: the kept page is used only when nobody answers.
    static let webAppPageWorker = #"""
    const name="cantrip-page",page="/";
    addEventListener("install",event=>{skipWaiting();event.waitUntil(caches.open(name).then(kept=>kept.add(page)))});
    addEventListener("activate",event=>event.waitUntil(clients.claim()));
    addEventListener("fetch",event=>{
      if(event.request.mode!=="navigate"||new URL(event.request.url).pathname!==page)return;
      event.respondWith((async()=>{
        const kept=await caches.open(name);
        try{
          const response=await fetch(page,{cache:"no-store",redirect:"manual",signal:AbortSignal.timeout(6000)});
          if([502,503,504].includes(response.status))return await kept.match(page)||response;
          if(response.ok)event.waitUntil(kept.put(page,response.clone()));
          return response}
        catch(error){const old=await kept.match(page);if(old)return old;throw error}})())});
    """#
}
