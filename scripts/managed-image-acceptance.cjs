// Root-owned local test service started with docker exec, outside the runner's
// process tree. The non-root PID 1 runner cannot terminate this test service.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const {execFileSync} = require('node:child_process');

async function main() {
  const selector=process.argv[2];
  let input='';for await(const chunk of process.stdin)input+=chunk;
  const {token}=JSON.parse(input);
  assert.match(token,/^[a-f0-9]{64}$/);
  assert.ok(['debian-12','ubuntu-22.04','ubuntu-24.04'].includes(selector));
  assert.equal(process.getuid(),0);
  const probe=JSON.parse(execFileSync('/usr/local/bin/moonhub-runner',['execute','--probe-environment'],{encoding:'utf8'}));
  const release=Object.fromEntries(probe.os_release.split('\n').filter(line=>line.includes('=')).map(line=>{
    const index=line.indexOf('=');return [line.slice(0,index),line.slice(index+1).replace(/^"|"$/g,'')];
  }));
  assert.equal(probe.environment_protocol, 1);
  assert.equal(probe.assignment_version, 20);
  assert.equal(probe.architecture, 'x64');
  // This isolated profile runs without a Docker socket. Only the privileged
  // Linux CI image must provide containers, checked by runner_release.py.
  for (const feature of ['scripts', 'actions', 'checkout', 'moonbit', 'oidc', 'api',
                         'dependencies', 'secrets', 'reports']) {
    assert.ok(probe.capabilities.includes(feature), 'missing runner capability ' + feature);
  }
  assert.equal(`${release.ID}-${release.VERSION_ID}`,selector);
  let execution='',conclusion='',sequence=0n,steps=0,source=false;
  const logs=[];
  const server=http.createServer(async(req,res)=>{
    try {
      assert.ok(req.headers.authorization===`Bearer ${token}`,'invalid acceptance credentials');
      if(req.method==='GET' && new URL(req.url,'http://localhost').pathname.endsWith('/source')) {
        source=true;res.writeHead(200,{'Content-Type':'application/x-tar','Content-Length':1024});res.end(Buffer.alloc(1024));return;
      }
      let text='';for await(const chunk of req){text+=chunk;assert.ok(text.length<65536);}
      const body=JSON.parse(text),operation=req.url.split('/').pop();
      assert.ok(['start','heartbeat','logs','steps','complete'].includes(operation));
      if(operation==='start'){assert.match(body.execution_id,/^[a-f0-9]{32}$/);execution=body.execution_id;}
      if(operation==='logs'){assert.equal(BigInt(body.sequence),sequence+1n);sequence++;assert.ok(!body.text.includes(token));logs.push(body.text);}
      if(operation==='steps')steps++;
      if(operation==='complete'){
        assert.equal(BigInt(body.last_log_sequence),sequence);conclusion=body.conclusion;
        assert.equal(conclusion,'success');assert.ok(execution);assert.ok(steps>=2);assert.ok(source);
        assert.ok(logs.join('').includes('managed-image-step-ok'));
        // PID 1 must have killed and reaped every task process before reporting.
        for(const pid of fs.readdirSync('/proc').filter(value=>/^\d+$/.test(value) && value!=='1')) {
          let status;try{status=fs.readFileSync(`/proc/${pid}/status`,'utf8');}catch(error){if(error.code==='ENOENT')continue;throw error;}
          assert.ok(!/^Uid:\s+10001\s/m.test(status),'task descendant survived cleanup');
        }
        fs.writeSync(1,JSON.stringify({accepted:true,selector})+'\n');
      }
      const now=Date.now();res.writeHead(200,{'Content-Type':'application/json',Connection:'close'});
      res.end(JSON.stringify({version:1,execution_id:execution,attempt_id:'1',state:conclusion?'completed':'running',
        lease_until_ms:String(now+60000),server_time_ms:String(now),deadline_ms:String(now+60000),
        cancel_requested:false,log_sequence:String(sequence),conclusion}));
    }catch(error){console.error(error.message);process.exitCode=1;res.writeHead(500);res.end('acceptance rejected request');}
  });
  await new Promise(resolve=>server.listen(18761,'127.0.0.1',resolve));
  fs.writeSync(1,JSON.stringify({ready:true})+'\n');
}
main().catch(error=>{console.error(error.message);process.exitCode=1;});
