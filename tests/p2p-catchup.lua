-- Standalone from the repository root, or dofile(ROOT..'/tests/p2p-catchup.lua')
-- before the suite's test loop. All traffic runs through the real Lua modules.
local root=ROOT or 'addon'
local test=test or function(name,fn) fn(); print('PASS '..name) end
local function eq(a,b) assert(a==b,tostring(a)..' ~= '..tostring(b)) end
local function count(t) local n=0; for _ in pairs(t) do n=n+1 end; return n end
local function network()
    LiLiBanque={}
    for _,module in ipairs({'Core','Wire','Sync'}) do dofile(root..'/LiLiBanque/'..module..'.lua') end
    local api=LiLiBanque
    local net={now=0,wall=2000000000,peers={},messages={},tx={}}
    local inspect=api.Wire.receiver()
    function net:join(i,name,db,characterState,journal)
        local peer={name=name,core=api.Core,guild='Guilde de test'}; net.peers[i]=peer
        peer.db,peer.characterState=api.Core.init(db,characterState,peer.guild)
        peer.state=api.Core.accountJournal(peer.db,journal,peer.characterState,name,net.wall)
        peer.sync=api.Sync.new(peer.db,peer.state,name,peer.guild,function(msg)
            assert(#msg<255)
            if peer.lastSend then assert(net.now-peer.lastSend>=0.34999,'cadence dépassée') end
            peer.lastSend=net.now
            if peer.sendResult then
                local result=peer.sendResult(msg)
                if result then return result end
            end
            local payload=inspect:push(name,msg,net.now)
            local fields=payload and api.Wire.unpack(payload)
            if fields then net.tx[#net.tx+1]={from=i,at=net.now,fields=fields} end
            if not net.drop or not net.drop(i,msg,fields) then
                net.messages[#net.messages+1]={from=i,msg=msg}
            end
            return 0
        end,function() return net.now end,function() return net.wall end)
        return peer
    end
    net:join(1,'Orin Fictif'); net:join(2,'Velka Fictive')
    function net:step()
        self.now=self.now+0.36
        for _,p in ipairs(self.peers) do if not p.offline then p.sync:tick(self.now,p.locked) end end
        for _,m in ipairs(self.messages) do
            local p=self.peers[3-m.from]
            if not p.offline then p.sync:receive(m.msg,'OFFICER',self.peers[m.from].name..'-Realm') end
        end
        self.messages={}
    end
    function net:untilAt(seconds,predicate)
        local deadline=self.now+seconds
        while self.now<deadline do
            if predicate and predicate() then return true end
            self:step()
        end
        return predicate and predicate()
    end
    function net:scan(i,rows,at)
        local p=self.peers[i]; return p.core.scan(p.db,p.state,'ledger',rows,at,p.name)
    end
    function net:observations(i)
        local p=self.peers[i]; return p.core.observations(p.db,p.state,'ledger')
    end
    return net,net.peers[1],net.peers[2],api.Wire
end
local function deposit(name,ts,copper)
    return {kind='deposit',name=name,ts=ts,tsPrecision=3600,copper=copper or 40000}
end

test('relais : chaque export prouve les deux dépôts avant le premier accord',function()
    for _,long in ipairs({1,2}) do
        local net,a,b=network()
        local single=3-long
        local old=deposit('Silex Songe',net.wall-60)
        local current=deposit('Silex Songe',net.wall)
        net:scan(single,{old},net.wall-60)
        net:scan(long,{current,current},net.wall)
        assert(net:untilAt(60,function()
            for _,p in ipairs({a,b}) do
                if p.sync:status().state=='matched' and long==2 then
                    assert(p.db.ledgerEvidence,'accord prématuré, témoin manquant pour '..p.name)
                end
            end
            return a.sync:status().state=='matched' and b.sync:status().state=='matched'
        end))
        for _,p in ipairs({a,b}) do
            eq(count(p.db.ledger),2)
            if long==2 then
                eq(count(p.db.ledgerEvidence),1)
                local slot,r=next(p.db.ledgerEvidence)
                assert(p.db.ledger[slot] and not p.db.ledger[r.id]); eq(r.source,b.name)
                eq(r.seenAt,net.wall); eq(r.ts,current.ts); eq(r.copper,40000)
                eq(r.id,'L:'..b.name..':'..net.wall..':1')
                p.db.ledgerEvidence=nil
                p.core.accountJournal(p.db,p.state,p.characterState,p.name,net.wall)
                eq(p.db.ledgerEvidence[slot].id,r.id)
            else eq(p.db.ledgerEvidence,nil) end
            dofile(root..'/LiLiBanque/Export.lua')
            local text,json=LiLiBanque.Export.build(p.db)
            eq(not not json:find('"ledgerEvidence"',1,true),long==2)
            if PY_CHECK then eq(PY_CHECK(text,p.db),'ok') end
        end
    end
end)

test('relais : une preuve hors fenêtre ne bloque pas une autre composante, même après perte',function()
    local net,a,b=network()
    local x,y='Silex Songe','Cendre Fictive'
    local t=net.wall
    net:scan(1,{deposit(x,t-60),deposit(y,t-60)},t-60)
    net:scan(2,{deposit(x,t-3600),deposit(y,t),deposit(x,t),deposit(y,t)},t)
    local lost=false
    net.drop=function(from,_,f)
        if from==2 and f and f[1]=='P' and not lost then lost=true; return true end
    end
    net:untilAt(610)
    local asked={}
    for _,packet in ipairs(net.tx) do
        local f=packet.fields
        if packet.from==1 and f[1]=='Q' then
            local name=a.db.ledger[f[7]].name
            asked[name]=(asked[name] or 0)+1
        end
    end
    assert(asked[x] and asked[y] and asked[y]>=2 and lost,'la preuve disponible doit être redemandée')
    dofile(root..'/LiLiBanque/Export.lua')
    for _,p in ipairs({a,b}) do
        assert(p.sync:status().state~='matched','preuve de X toujours absente')
        eq(count(p.db.ledger),4); eq(count(p.db.ledgerEvidence),1)
        local slot,r=next(p.db.ledgerEvidence)
        eq(p.db.ledger[slot].name,y); eq(r.name,y); eq(r.source,b.name); eq(r.copper,40000)
        if PY_CHECK then eq(PY_CHECK(LiLiBanque.Export.build(p.db),p.db),'ok') end
    end
end)

test('relais : deux D seuls ne prouvent pas deux positions ; perte, reprise et rejeu',function()
    local net,a,b,W=network()
    local r=deposit('Silex Songe',net.wall)
    net:scan(1,{r},net.wall); net:scan(2,{r,r},net.wall)
    local proof
    net.drop=function(from,_,fields)
        if fields and fields[4]=='ledgerProof' and fields[1]=='P' then
            proof=fields; return true
        end
    end
    net:untilAt(45)
    eq(count(a.db.ledger),2); eq(count(net:observations(1)),3); eq(a.db.ledgerEvidence,nil)
    assert(a.sync:status().state~='matched' and b.sync:status().state~='matched')
    assert(proof,'aucune preuve émise')
    local left,right=proof[8]:match('^([^\n]+)\n([^\n]+)$')
    assert(left and right); eq(#proof,8)
    local function reject(ids,channel,sender)
        local f=a.core.copy(proof); f[8]=ids
        for _,m in ipairs(W.chunks(W.pack(f),'bad')) do
            a.sync:receive(m,channel or 'OFFICER',sender or b.name..'-Realm')
        end
        eq(a.db.ledgerEvidence,nil); eq(next(a.state.ledgerCohorts),nil); eq(count(a.db.ledger),2)
    end
    reject(proof[8],'GUILD'); reject(proof[8],'OFFICER','Autre')
    reject(left); reject(left..'\n'..left); reject(left..'\n'..right..'\n'..right)
    reject('L:Inconnu:1:1\n'..right); reject(proof[7]..'\n'..right)
    a.state.inferred.ledger[left]=true; reject(proof[8]); a.state.inferred.ledger[left]=nil
    local original=net:observations(1)[left]
    original.tsPrecision=7200; reject(proof[8]); original.tsPrecision=3600
    net.drop=nil; a.sync:hello(); b.sync:hello()
    assert(net:untilAt(45,function() return a.sync:status().state=='matched' and b.sync:status().state=='matched' end))
    eq(count(a.db.ledgerEvidence),1); eq(count(a.db.ledger),2)
    for _,m in ipairs(W.chunks(W.pack(proof),'again')) do a.sync:receive(m,'OFFICER',b.name..'-Realm') end
    eq(count(a.db.ledgerEvidence),1); eq(count(a.db.ledger),2)
    -- A new request for proof disowns an earlier K even if H is unchanged.
    local q={'Q',a.guild,a.name,'ledgerProof',b.name,proof[6],proof[7]}
    for _,m in ipairs(W.chunks(W.pack(q),'againQ')) do a.sync:receive(m,'OFFICER',b.name..'-Realm') end
    assert(a.sync:status().state~='matched','ancienne confirmation réutilisée')
end)

test('relais : une troisième position non certifiée ne complète pas une paire',function()
    local net,a,b=network()
    local r=deposit('Silex Songe',net.wall)
    net:scan(1,{r},net.wall); net:scan(2,{r,r},net.wall)
    -- An extra D from the same origin does not put it in the native pair.
    local extra=b.core.copy(r); extra.id='L:'..b.name..':'..net.wall..':3'
    extra.source=b.name; extra.seenAt=net.wall
    b.core.merge(b.db,b.state,'ledger',extra)
    net:untilAt(50)
    eq(count(a.db.ledger),3); eq(count(b.db.ledger),3)
    assert(a.sync:status().state~='matched' and b.sync:status().state~='matched')
    eq(a.db.ledgerEvidence,nil); eq(next(a.state.ledgerCohorts),nil)
    for _,packet in ipairs(net.tx) do assert(packet.fields[1]~='P','une paire ne certifie pas trois positions') end
end)

test('relais successifs : composantes disjointes et troisième officier sans relecture',function()
    for _,pair in ipairs({false,true}) do
        local net,a,b=network()
        local old=deposit('Silex Songe',net.wall-18000)
        local recent=deposit('Silex Songe',net.wall)
        local n=pair and 4 or 3
        net:scan(1,{old,recent},net.wall)
        net:scan(2,pair and {old,old,recent,recent} or {old,recent,recent},net.wall)
        local function check(p)
            assert(net:untilAt(50,function() return a.sync:status().state=='matched' and p.sync:status().state=='matched' end),
                'pas de convergence des preuves pour '..p.name)
            for _,peer in ipairs({a,p}) do
                eq(count(peer.db.ledger),n); eq(count(peer.db.ledgerEvidence),n-2)
                for slot,r in pairs(peer.db.ledgerEvidence) do
                    eq(peer.db.ledger[slot].ts,r.ts); eq(r.source,b.name)
                end
            end
        end
        check(b)
        local third=net:join(2,'Mélisse Fictive')
        a.sync:hello(); check(third)
        eq(third.db.goldScans,nil); eq(#third.db.gaps,0); eq(#third.db.bankMoney,0)
    end
end)

test('statut: le retour sur le main ne déclare pas égal un pair encore en retard',function()
    for _,altName in ipairs({'Arin Fictif','Zorin Fictif'}) do
        local net,main,peer=network()
        local old=deposit('Ancien déposant',net.wall-10800)
        local recent=deposit('Déposant récent',net.wall-3600,100000)
        net:scan(1,{old},net.wall-100)
        assert(net:untilAt(20,function() return count(peer.db.ledger)==1 end))
        local alt=net:join(1,altName,main.db,nil,main.state)
        net:scan(1,{old,recent},net.wall-50)
        eq(count(alt.db.ledger),2)
        local returned=net:join(1,main.name,alt.db,main.characterState,alt.state)
        returned.sync:hello()
        peer.sync:hello()
        for _=1,130 do
            if count(peer.db.ledger)<2 then
                assert(returned.sync:status().state~='matched' and peer.sync:status().state~='matched','même journal annoncé avant la réception')
            end
            net:step()
        end
        eq(count(returned.db.ledger),2); eq(count(peer.db.ledger),2)
        local added,gap=net:scan(1,{old,recent},net.wall)
        eq(added,0); eq(not not gap,false)
        assert(net:untilAt(60,function() return returned.sync:status().state=='matched' and peer.sync:status().state=='matched' end))
    end
end)
local function recentFirst(net,history)
    local newest=deposit(string.rep('É',55)..' Récent',net.wall-8000)
    local twin=deposit('Don identique',net.wall-12500)
    -- The most recent transactions have *older scan* timestamps than the imported history.
    net:scan(1,{newest,twin,twin},net.wall-2000)
    net:scan(2,{twin},net.wall-1900)
    local older={}
    for i=1,history do older[i]=deposit('Historique '..i,net.wall-30000-i*60) end
    net:scan(1,older,net.wall-1000)
    return newest
end

test('catch-up: montant récent avant les pages historiques, puis convergence sans doublon',function()
    local net,a,b,W=network()
    local newest=recentFirst(net,480)
    local peak=0
    assert(net:untilAt(20,function()
        peak=math.max(peak,a.sync.q:size())
        for _,row in pairs(b.db.ledger) do if row.name==newest.name then return true end end
    end),'le don récent doit arriver dans les 20 s malgré 480 lignes historiques')
    assert(count(b.db.ledger)<=3,'des lignes anciennes sont arrivées avant le don le plus récent')
    assert(peak<=40,'un inventaire ne doit pas remplir la file de transport')
    assert(net:untilAt(500,function() return count(b.db.ledger)==483 and count(net:observations(1))==484 end))
    eq(W.digest(net:observations(1)),W.digest(net:observations(2)))
    eq(count(a.db.ledger),483); eq(count(b.db.ledger),483)
    local received=b.sync.transferred
    net:untilAt(250)
    eq(b.sync.transferred,received)
end)

test('catch-up: un fragment D perdu est redemandé avant la fin du parcours historique',function()
    local net,a,b,W=network()
    local newest=recentFirst(net,480)
    local dropped
    net.drop=function(from,msg,fields)
        if not dropped and from==1 and fields and fields[1]=='D' and fields[8]==newest.name then
            assert(tonumber(msg:match('^1|[^|]+|(%d+)|'))>1,'le D visé doit être fragmenté')
            dropped=net.now
            return true
        end
    end
    assert(net:untilAt(25,function()
        for _,row in pairs(b.db.ledger) do if row.name==newest.name then return true end end
    end),'une redemande ciblée doit réparer le D perdu pendant le parcours')
    assert(dropped and count(b.db.ledger)<483)
    assert(net:untilAt(500,function() return count(b.db.ledger)==483 and count(net:observations(1))==484 end))
    eq(W.digest(net:observations(1)),W.digest(net:observations(2)))
    eq(a.sync.transferred,1); eq(b.sync.transferred,483)
end)

test('statut: égalité fraîche du journal uniquement, invalidée par un nouveau relevé',function()
    local net,a,b=network()
    local function status(p) return p.sync:status(net.now).state end
    eq(status(a),'idle')
    b.offline=true; a.sync:hello(); net:untilAt(2)
    eq(status(a),'waiting')
    b.offline=false; b.state.bankScanAt=net.wall-1; b.sync:bankScan()
    -- A marker and an empty transport queue are not a comparison.
    net.drop=function(from,_,fields) return from==2 and (not fields or fields[1]~='B') end
    net:untilAt(3); eq(a.state.bankScanAt,net.wall-1); assert(status(a)~='matched')
    net.drop=nil; b.sync:hello()
    assert(net:untilAt(3,function() return status(a)=='matched' end))
    eq(a.sync:status(net.now).peer,b.name)
    net:scan(1,{deposit('Nouveau don fictif',net.wall-3600)},net.wall)
    eq(status(a),'checking') -- before any tick / hello after local Core.scan
    a.sync:hello()
    assert(net:untilAt(8,function() return status(b)=='catchup' end))
    assert(net:untilAt(10,function() return count(b.db.ledger)==1 end))
    assert(status(b)~='matched','recevoir le dernier D ne remplace pas un H de contrôle')
    a.sync:hello(); b.sync:hello()
    assert(net:untilAt(10,function() return status(a)=='matched' and status(b)=='matched' end))
    b.offline=true; net:untilAt(180)
    eq(status(a),'waiting')
end)

test('transport: un D invalide et durablement refusé ne bloque pas le reste du journal',function()
    local net,a,b=network()
    local rejected=0
    a.sendResult=function(msg)
        if msg:find('Don refuse',1,true) then rejected=rejected+1; return 2 end -- InvalidMessage
    end
    net:scan(1,{deposit('Don refuse',net.wall-3600),deposit('Don suivant',net.wall-7200)},net.wall)
    assert(net:untilAt(25,function() return count(b.db.ledger)==1 end),'le paquet suivant doit passer malgré un InvalidMessage permanent')
    for _,r in pairs(b.db.ledger) do eq(r.name,'Don suivant') end
    assert(rejected>=1 and rejected<=2)
    a.sendResult=nil
    assert(net:untilAt(150,function() return count(b.db.ledger)==2 end),'le prochain inventaire doit reprendre la ligne refusée')
end)

test('statut: pause sur lockdown et limites, blocage sur refus du canal, puis reprise',function()
    local net,a,b=network()
    local function status() return a.sync:status(net.now).state end
    a.locked=true; net:untilAt(2); eq(status(),'paused'); eq(a.lastSend,nil)
    a.locked=false
    local code=11
    a.sendResult=function() return code end
    net:untilAt(2); eq(status(),'paused')
    code=3; net:untilAt(5); eq(status(),'paused')
    code=8; net:untilAt(5); eq(status(),'paused')
    code=10; net:untilAt(6); eq(status(),'blocked') -- NotInGuild
    code=nil
    net:scan(1,{deposit('Don après la pause',net.wall-3600)},net.wall)
    assert(net:untilAt(180,function() return count(b.db.ledger)==1 and status()=='matched' end))
end)

test('catch-up: inventaire perdu et pair absent, reconvergence sur le prochain H',function()
    local net,a,b,W=network()
    local newest=recentFirst(net,90)
    local dropped
    net.drop=function(from,_,fields)
        if not dropped and from==1 and fields and fields[1]=='I' and fields[4]=='ledger' then
            dropped=true
            return true -- last fragment (or the whole page, if it fit)
        end
    end
    assert(net:untilAt(15,function() return dropped end))
    b.offline=true; net:untilAt(160)
    eq(a.sync:status(net.now).state,'waiting')
    b.offline=false
    assert(net:untilAt(175,function() return count(b.db.ledger)==93 and count(net:observations(1))==94 end))
    eq(W.digest(net:observations(1)),W.digest(net:observations(2)))
    assert(net:untilAt(10,function() return a.sync:status(net.now).state=='matched' end))
    local hasNewest=false
    for _,r in pairs(b.db.ledger) do if r.name==newest.name then hasNewest=true end end
    assert(hasNewest)
end)
