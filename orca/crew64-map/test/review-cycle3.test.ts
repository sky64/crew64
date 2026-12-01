import { assert, mockHost, mountWorker, test } from 'orca/testing'
import * as main from '../src/main'
import { LocalSource } from '../src/sources'
const ROOT='/repo',WT='/wt'
const ledger={repo:{build_map:true,repo_root:ROOT,review_cycles:2},plans:[{plan:'docs/superpowers/plans/a.md',tasks:[{task:1,title:'task',worktree:WT,branch:'a',last_event:'dispatched',tokens_in:null,tokens_out:null}]}],skipped_lines:0}
const ws={id:'w',kind:'worktree',path:WT,branch:'a',name:'a',hostId:'local'}
const now=()=>Date.now()
// Codex's reproducing probes from the task 5 cycle-3 review, kept as regression tests.
type Attention = { categories: string[]; requiresAction: boolean }
function source(attention: Attention = { categories: [], requiresAction: false }, liveness: Record<string, unknown> = { verdict: 'live', observedAt: now() }) {
 return new LocalSource({exec:async(cmd,args)=>{
 if(cmd==='gh')return '[]'
 if(cmd==='git')return ROOT+'/.git'
 if(cmd==='python3')return args[2]==='path'?'/state':JSON.stringify(ledger)
 if(args[0]==='worktree')return JSON.stringify({result:{worktrees:[{path:ROOT,repoId:'r',branch:'main'},{path:WT,repoId:'r',branch:'a'}]}})
 if(args[0]==='terminal')return JSON.stringify({result:{terminals:[]}})
 if(args[1]==='worker-list')return JSON.stringify({result:{workers:[{dispatchId:'ctx',taskId:'task',workerState:'ready',agentTerminalHandle:'structworker_w',projection:{workspace:{id:'r::/wt'},stage:{worker:'ready',dispatch:'dispatched',activity:'working'},liveness:{...liveness,observedAt:now()},attention}}]}})
 return JSON.stringify({result:{messages:[]}})
 },fs:{exists:async p=>p==='/shim'||p==='/c/tools/crew64_ledger.py',readdir:async()=>[],readFile:async()=>'',realpath:async p=>p,isSymlink:async()=>false},home:'/h',env:{},now,settings:async()=>({orcaCli:'/shim',crew64Root:'/c'})})
}
async function mount(s: LocalSource){return mountWorker({default:o=>main.activateWith(o,{source:s,watch:()=>({close(){}}),intervalMs:0,debounceMs:1}),deactivate:main.deactivate},{host:mockHost({results:{'workspace.list':{workspaces:[ws],truncated:false},'workspace.readContext':{branch:'a',displayName:'a',terminals:[]}}})})}
test('unverifiableAttentionIsUnknownNotBlocked',async()=>{
 const s=source({categories:['unverifiable'],requiresAction:true},{verdict:'unverifiable',reason:'missing_status'})
 const w=await mount(s);try{const v=await w.request('view');assert.equal(v.rows[0].state,'unknown')}finally{await w.deactivate()}
})
test('freshSnapshotSupersedesAnOlderBlockedEvent',async()=>{
 const s=source();const w=await mount(s)
 try{await w.request('view');await w.emit('agent.status.changed',{workspaceId:'w',terminalId:'structworker_w',paneKey:'p',state:'blocked',receivedAt:now()-1000});const v=await w.request('view');assert.equal(v.rows[0].state,'working')}finally{await w.deactivate()}
})
