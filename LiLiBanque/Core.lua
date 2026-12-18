-- LiLiBanque: pure data layer, Lua 5.1. No WoW globals or executable deserialization.
LiLiBanque = LiLiBanque or {}
local C = {}; LiLiBanque.Core = C
C.VERSION = '1.4.7'
local moneyKinds = {deposit=true,withdraw=true,repair=true,withdrawForTab=true,buyTab=true,depositSummary=true}
local eventKinds = {join=true,leave=true,remove=true,promote=true,demote=true,invite=true}
function C.copy(t) local o={}; for k,v in pairs(t) do o[k]=v end; return o end
local function initState(s)
    s=s or {}; s.markers=s.markers or {}; s.aliases=s.aliases or {}; s.claims=s.claims or {}; s.seq=s.seq or 0
    return s
end
function C.init(db,s,guild)
    if db and db.schema ~= 1 then return nil,nil,'Version de données non prise en charge' end
    db=db or {schema=1,guild=guild}; db.addonVersion=C.VERSION
    for _,k in ipairs({'scannedBy','ledger','events','bankMoney','gaps'}) do db[k]=db[k] or {} end
    db.roster=db.roster or {scannedAt=0,members={}}
    return db,initState(s)
end
function C.age(now,y,m,d,h)
    y,m,d,h=tonumber(y) or 0,tonumber(m) or 0,tonumber(d) or 0,tonumber(h) or 0
    local precision=y>0 and 31622400 or m>0 and 2678400 or d>0 and 86400 or 3600
    return math.max(0,now-(y*365.25*86400+m*30.4375*86400+d*86400+h*3600)),precision
end
function C.valid(col,r)
    if type(r)~='table' or type(r.id)~='string' or #r.id<1 or #r.id>200 then return false end
    if type(r.ts)~='number' or r.ts<0 or r.ts>4102444800 or r.ts~=r.ts then return false end
    if type(r.tsPrecision)~='number' or r.tsPrecision~=r.tsPrecision or r.tsPrecision<1 or r.tsPrecision>63072000 then return false end
    if col=='ledger' then
        return moneyKinds[r.kind] and type(r.name)=='string' and #r.name<=150 and type(r.source)=='string' and #r.source<=150
            and type(r.seenAt)=='number' and r.seenAt==r.seenAt and r.seenAt>=0 and r.seenAt<=4102444800 and type(r.copper)=='number' and r.copper>=0 and r.copper<=1e15 and r.copper==math.floor(r.copper)
    end
    return col=='events' and eventKinds[r.kind] and type(r.player)=='string' and #r.player<=150 and type(r.actor)=='string' and #r.actor<=150 and (r.rank==nil or type(r.rank)=='string' and #r.rank<=150)
end
function C.same(a,b,col)
    if not a or not b or a.kind~=b.kind then return false end
    if col=='ledger' then
        if a.name~=b.name or a.copper~=b.copper then return false end
    elseif a.player~=b.player or a.actor~=b.actor or a.rank~=b.rank then return false end
    return math.abs(a.ts-b.ts)<=a.tsPrecision+b.tsPrecision
end
local function origin(r) return r.id:match('^[LE]:([^:]+)') or r.source or r.id end
local function tables(s,col)
    s.aliases[col]=s.aliases[col] or {}; s.claims[col]=s.claims[col] or {}; s.markers[col]=s.markers[col] or {}
    return s.aliases[col],s.claims[col],s.markers[col]
end
local function resolve(aliases,id)
    local n=0
    while aliases[id] and aliases[id]~=id and n<100 do id=aliases[id]; n=n+1 end
    return id
end

-- Only a native scan can certify that several originals occupied distinct
-- positions. Neither a relay nor an inferred legacy observation can do so.
local EVIDENCE_LIMIT,EVIDENCE_BYTES=200,64*1024
local function evidenceKey(r) return r.kind..':'..r.copper..':'..r.name end
local function exactOriginal(s,id,observer)
    local r=s.observations.ledger[id]
    if not r or (s.inferred and s.inferred.ledger and s.inferred.ledger[id]) then return end
    local o,at=id:match('^L:([^:]+):(%d+):%d+$')
    if o==observer and tonumber(at)==r.seenAt and r.name~='' then return r end
end
local function certifyLedger(s,db,ids,rows,observer)
    local aliases,claims=tables(s,'ledger'); local cohorts,seen={},{}
    for i,id in pairs(ids) do
        local slot=resolve(aliases,id)
        local claim=(claims[slot] or {})[observer] or (claims[id] or {})[observer] or id
        local r=exactOriginal(s,claim,observer)
        if r and db.ledger[slot] and not seen[slot] and C.same(r,rows[i],'ledger') then
            seen[slot]=true
            local key=evidenceKey(r); cohorts[key]=cohorts[key] or {}; cohorts[key][#cohorts[key]+1]=claim
        end
    end
    for _,cohort in pairs(cohorts) do
        if #cohort>1 and #cohort<=EVIDENCE_LIMIT then
            table.sort(cohort)
            local previous=s.ledgerCohorts[cohort[1]]
            -- A shorter rescan must not erase proof of a larger cohort.
            if not previous or #cohort>#previous then s.ledgerCohorts[cohort[1]]=cohort end
        end
    end
end
local function componentEvidence(windows,first,last,observer,lo,hi,evidence)
    local pending,canonicalObservers={},{}; local count,size=0,0
    for i=first,last do
        local w=windows[i]; local slot,r,o=w.slot,w.original,w.observer
        canonicalObservers[o]=(canonicalObservers[o] or 0)+1
        if canonicalObservers[o]==last-first+1 then return end
        if o~=observer then
            -- A witness cannot bridge components or widen its canonical range.
            if evidence[slot] or r.ts-r.tsPrecision<lo or r.ts+r.tsPrecision>hi then return end
            -- Conservative allowance for quoted / escaped Lua fields too.
            size=size+256+4*(#slot+#r.id+#r.name+#r.source)
            pending[slot]=r; count=count+1
        end
    end
    if count>0 then return pending,count,size end
end
local function refreshLedgerEvidence(db,s)
    if not s.ledgerCohorts or not next(s.ledgerCohorts) then db.ledgerEvidence=nil; return end
    local aliases=tables(s,'ledger'); local keys={}; local evidence={}; local n,bytes=0,0
    for key in pairs(s.ledgerCohorts) do keys[#keys+1]=key end
    table.sort(keys)
    for _,key in ipairs(keys) do
        local cohort=s.ledgerCohorts[key]; local observer=origin(s.observations.ledger[key] or {id=key})
        local seen,windows={},{}; local valid=true
        for _,id in ipairs(cohort) do
            local r=exactOriginal(s,id,observer); local slot=resolve(aliases,id); local row=db.ledger[slot]
            if not r or not row or seen[slot] or not C.same(r,row,'ledger') then valid=false; break end
            seen[slot]=true
            windows[#windows+1]={lo=row.ts-row.tsPrecision,hi=row.ts+row.tsPrecision,slot=slot,original=r,observer=origin(row)}
        end
        if valid then
            -- Equal movements from the same native scan need not share a date
            -- range. Partition the canonical windows before assessing evidence.
            table.sort(windows,function(a,b) return a.lo<b.lo or a.lo==b.lo and a.slot<b.slot end)
            local first=1
            while first<=#windows do
                local last,lo,hi=first,windows[first].lo,windows[first].hi
                while last<#windows and windows[last+1].lo<=hi do
                    last=last+1; hi=math.max(hi,windows[last].hi)
                end
                if last>first then
                    local pending,count,size=componentEvidence(windows,first,last,observer,lo,hi,evidence)
                    if pending and n+count<=EVIDENCE_LIMIT and bytes+size<=EVIDENCE_BYTES then
                        for slot,r in pairs(pending) do evidence[slot]=C.copy(r) end
                        n=n+count; bytes=bytes+size
                    end
                end
                first=last+1
            end
        end
    end
    db.ledgerEvidence=next(evidence) and evidence or nil
end

-- An equal set of D records is insufficient if a connected date window
-- spans several canonical observers. In that case the server also needs a
-- complete native cohort. Only request/relay IDs already in the inventory.
function C.ledgerProofs(db,s)
    local groups,proofs,byOriginal={},{},{}
    for id,r in pairs(db.ledger) do
        local key=evidenceKey(r)
        local group=groups[key] or {}; groups[key]=group
        group[#group+1]={slot=id,observer=origin(r),lo=r.ts-r.tsPrecision,hi=r.ts+r.tsPrecision}
    end
    for _,windows in pairs(groups) do
        if #windows>1 then
            table.sort(windows,function(a,b) return a.lo<b.lo or a.lo==b.lo and a.slot<b.slot end)
            local first=1
            while first<=#windows do
                local start=windows[first]; local last,hi,mixed=first,start.hi,false
                while last<#windows and windows[last+1].lo<=hi do
                    last=last+1; hi=math.max(hi,windows[last].hi)
                    if windows[last].observer~=start.observer then mixed=true end
                end
                if mixed then
                    local slots,ids,observer={},{}
                    local complete=true
                    for i=first,last do
                        local slot=windows[i].slot; slots[slot]=true
                        local r=db.ledgerEvidence and db.ledgerEvidence[slot] or db.ledger[slot]
                        observer=observer or origin(r)
                        if origin(r)~=observer then complete=false end
                        ids[#ids+1]=r.id
                    end
                    local component={slots=slots,n=#ids,lo=start.lo,hi=hi}
                    proofs[start.slot]=component
                    if complete then
                        for _,id in ipairs(ids) do byOriginal[id]=component end
                    end
                end
                first=last+1
            end
        end
    end
    -- A D from the same observer outside the native cohort must never
    -- acquire a position by association. Require a *single* certificate
    -- containing the entire component, even when re-relaying.
    if next(byOriginal) then
        for _,cohort in pairs(s.ledgerCohorts or {}) do
            local found={}
            for _,id in ipairs(cohort) do
                local component=byOriginal[id]
                if component and not component.ids then
                    local ids=found[component] or {}; found[component]=ids
                    ids[#ids+1]=id
                    if #ids==component.n then component.ids=ids end
                end
            end
        end
    end
    return proofs
end

-- A targeted certificate names original IDs, never amounts or dates. Require
-- one exact original per resolved slot in this component. D alone, inferred
-- legacy claims and even a valid cohort from a different window can't qualify.
function C.acceptLedgerProof(db,s,component,ids)
    if not s.ledgerCohorts or not component or component.ids or #ids~=component.n
        or #ids<2 or #ids>EVIDENCE_LIMIT then return end
    local observer=origin({id=ids[1]}); local seen={}
    for _,id in ipairs(ids) do
        local slot=resolve(s.aliases.ledger,id)
        local r=exactOriginal(s,id,observer)
        if not r or seen[slot] or not component.slots[slot] or not C.same(r,db.ledger[slot],'ledger')
            or origin(db.ledger[slot])~=observer and (r.ts-r.tsPrecision<component.lo or r.ts+r.tsPrecision>component.hi) then return end
        seen[slot]=true
    end
    table.sort(ids)
    local previous=s.ledgerCohorts[ids[1]]
    if previous and #previous>=#ids then return end
    s.ledgerCohorts[ids[1]]=ids
    refreshLedgerEvidence(db,s)
    return true
end

-- One claim per origin per occurrence: repeated equal rows from an officer are NOT a set.
local function mergeOne(db,s,col,r,used)
    if not C.valid(col,r) then return nil,false end
    local aliases,claims=tables(s,col); local records=db[col]; local incoming=r.id
    local id=resolve(aliases,incoming)
    if records[id] then if used then used[id]=true end; return id,false end
    local src=origin(r); local best
    for k,v in pairs(records) do
        claims[k]=claims[k] or {[origin(v)]=v.id}
        if not (used and used[k]) and not claims[k][src] and C.same(v,r,col) then
            if not best or math.abs(v.ts-r.ts)<math.abs(records[best].ts-r.ts) or math.abs(v.ts-r.ts)==math.abs(records[best].ts-r.ts) and k<best then best=k end
        end
    end
    if best then
        claims[best][src]=incoming
        -- IDs converge lexically, independently of which officer observed the row first.
        -- Observation metadata comes from the earliest known scan, never an average.
        local chosen=records[best]
        if col=='ledger' and r.seenAt<chosen.seenAt then chosen=r end
        if incoming<best then
            records[incoming]=C.copy(chosen); records[incoming].id=incoming; records[best]=nil
            claims[incoming]=claims[best]; claims[best]=nil; aliases[best]=incoming
            if used and used[best] then used[best]=nil; used[incoming]=true end
            best=incoming
        else
            aliases[incoming]=best
            records[best]=C.copy(chosen); records[best].id=best
        end
        if used then used[best]=true end
        return best,false
    end
    records[incoming]=C.copy(r); claims[incoming]={[src]=incoming}
    if used then used[incoming]=true end
    return incoming,true
end
-- Original observations stay private, never in the exported DB. Migrate the
-- old claim IDs before a canonical ID hides their origin. Old states did not keep
-- each observation's timestamp, so use their existing representative conservatively.
function C.observations(db,s,col)
    s.observations=s.observations or {}
    if not s.observations[col] then
        local all={}; local _,claims=tables(s,col)
        for id,r in pairs(db[col]) do
            all[id]=C.copy(r)
            for _,claim in pairs(claims[id] or {}) do
                local copy=C.copy(r); copy.id=claim
                if C.valid(col,copy) then all[claim]=copy end
            end
        end
        s.observations[col]=all
    end
    return s.observations[col]
end
function C.merge(db,s,col,r,used)
    if not C.valid(col,r) then return nil,false end
    local all=C.observations(db,s,col); local aliases,claims=tables(s,col)
    if all[r.id] then
        local id=resolve(aliases,r.id)
        if used then used[id]=true end
        return id,false
    end
    all[r.id]=C.copy(r)
    -- Reconcile only the connected overlap component. Replay *original* IDs in
    -- lexical order so the same evidence gives identical occurrence slots even
    -- when officers receive D messages in different orders.
    local group={[r.id]=r}; local changed=true
    while changed do
        changed=false
        for id,v in pairs(all) do
            if not group[id] then
                for _,known in pairs(group) do
                    if C.same(v,known,col) then group[id]=v; changed=true; break end
                end
            end
        end
    end
    local before=0; local removed={}
    for id in pairs(group) do
        local canonical=resolve(aliases,id)
        if db[col][canonical] and not removed[canonical] then
            removed[canonical]=true; before=before+1
        end
    end
    local ids={}; for id in pairs(group) do ids[#ids+1]=id end; table.sort(ids)
    local rebuilt={[col]={}}; local state={aliases={},claims={},markers={}}
    for _,id in ipairs(ids) do mergeOne(rebuilt,state,col,group[id]) end
    for id in pairs(removed) do db[col][id]=nil; claims[id]=nil end
    for id in pairs(group) do aliases[id]=nil end
    local after=0
    for id,v in pairs(rebuilt[col]) do
        db[col][id]=v; claims[id]=state.claims[col][id]; after=after+1
    end
    for _,id in ipairs(ids) do
        local canonical=resolve(state.aliases[col],id)
        if canonical~=id then aliases[id]=canonical end
    end
    local id=resolve(aliases,r.id)
    if used then used[id]=true end
    if col=='ledger' and not used and s.ledgerCohorts then refreshLedgerEvidence(db,s) end
    return id,after>before
end
function C.scan(db,s,col,rows,now,source)
    local aliases,_,markers=tables(s,col)
    local checkpoint=s.checkpoints and s.checkpoints[col]
    local prev=checkpoint and checkpoint.ids or markers[source] or {}; local used={}; local ids={}; local added=0
    local originals=checkpoint and C.observations(db,s,col)
    local overlap,finish=0,0
    -- Align the longest suffix ending with the last saved marker. Counts preserve duplicates.
    for n=math.min(#prev,#rows),1,-1 do
        for start=1,#rows-n+1 do
            local ok=true
            for j=1,n do
                local marker=prev[#prev-n+j]
                -- During rollout another character's legacy file may hold
                -- the rekey. The original row still proves continuity.
                local old=db[col][resolve(aliases,marker)] or originals and originals[marker]
                if not C.same(old,rows[start+j-1],col) then ok=false; break end
            end
            if ok then overlap=n; finish=start+n-1; break end
        end
        if overlap>0 then break end
    end
    local gap
    if #prev>0 and #rows>0 and overlap==0 and col=='ledger' then
        local from=checkpoint and checkpoint.at>0 and checkpoint.at or s.localLedgerAt or s.lastScan and s.lastScan.ok and s.lastScan.at
        if not from then
            for _,id in ipairs(prev) do
                local r=db.ledger[resolve(aliases,id)]
                if r and (not from or r.seenAt>from) then from=r.seenAt end
            end
        end
        -- Freeze the identity and the actual observer when the hole is found.
        -- The account's character list and the canonical ledger can change.
        local id=string.format('G1:%d:%d:%06x%06x%06x:%s',now,#db.gaps+1,
            math.random(0,0xffffff),math.random(0,0xffffff),math.random(0,0xffffff),source)
        db.gaps[#db.gaps+1]={at=now,reason='rollover',id=id,officer=source}
        gap={at=now,from=from}; s.lastGap=gap
    end
    if overlap>0 then
        for i=1,overlap do
            local id=resolve(aliases,prev[#prev-overlap+i]); ids[finish-overlap+i]=id; used[id]=true
        end
    end
    -- One logical observer follows this native journal across characters. If a
    -- later legacy checkpoint takes over, continue its existing ID prefix.
    -- Using the active character here would collapse a real second A in A,A.
    local observer=checkpoint and checkpoint.observer or source
    local prefix=(col=='ledger' and 'L:' or 'E:')..observer..':'..now..':'
    for i=1,#rows do
        if not ids[i] and (finish==0 or i>finish) then
            local r=C.copy(rows[i]); local all=C.observations(db,s,col)
            repeat s.seq=s.seq+1; r.id=prefix..s.seq until not all[r.id] and not db[col][r.id]
            if col=='ledger' then r.source=source; r.seenAt=now end
            local id,isNew=C.merge(db,s,col,r,used); ids[i]=id
            if isNew then added=added+1 end
        end
    end
    local nextMarkers={}; for i=1,#rows do if ids[i] then nextMarkers[#nextMarkers+1]=ids[i] end end
    -- An empty/denied response must never erase the previous continuity marker.
    if #nextMarkers>0 then
        if s.checkpoints then
            s.checkpoints[col]={ids=nextMarkers,at=now,observer=observer,native=true}
        else markers[source]=nextMarkers end
    end
    db.scannedBy[source]=now
    if col=='ledger' and #rows>0 then
        s.localLedgerAt=now
        if s.ledgerCohorts then certifyLedger(s,db,ids,rows,observer); refreshLedgerEvidence(db,s) end
    end
    return added,gap
end
-- The reminder also uses internal peer hints. Only Addon.scanMoney writes exportable proof.
function C.validScanAt(at,now)
    return type(at)=='number' and at==at and at>0 and at<=4102444800
        and at==math.floor(at) and at<=now+300
end

-- Incorporate one legacy character file without replaying it over the uploaded
-- ledger: its aliases/claims can explain old IDs, but it cannot delete or rekey
-- any row. Retain the legacy file intact (WoW writes the two files separately).
local function importEvidence(db,s,old,col)
    local records=db[col]; local aliases,claims=tables(s,col)
    local all,guesses=s.observations[col],s.inferred[col]
    local oldAliases=old.aliases and old.aliases[col] or {}
    local originals=old.observations and old.observations[col] or {}
    for id,r in pairs(originals) do
        if C.valid(col,r) and id==r.id and (not all[id] or guesses[id]) then
            all[id]=C.copy(r); guesses[id]=nil
        end
    end
    local function infer(id,r)
        if type(id)~='string' or not r or all[id] then return end
        local copy=C.copy(r); copy.id=id
        if C.valid(col,copy) then all[id]=copy; guesses[id]=true end
    end
    local function target(id)
        if records[id] then return id end
        local current=resolve(aliases,id)
        if records[current] then return current end
        current=resolve(aliases,resolve(oldAliases,id))
        if records[current] then return current end
    end
    local function link(id,to)
        if not to or type(id)~='string' or records[id] then return end
        if not records[resolve(aliases,id)] then aliases[id]=to end
    end
    for id,to in pairs(oldAliases) do
        local canonical=target(to)
        link(id,canonical); infer(id,records[canonical] or all[to])
    end
    for id,entries in pairs(old.claims and old.claims[col] or {}) do
        local canonical=target(id)
        local r=records[canonical] or all[id]
        for observer,claim in pairs(entries) do
            infer(claim,r); link(claim,canonical)
            if canonical and all[claim] then
                claims[canonical]=claims[canonical] or {[origin(records[canonical])]=canonical}
                claims[canonical][observer]=claims[canonical][observer] or claim
            end
        end
    end
    for id,r in pairs(records) do infer(id,r) end
end

local function legacyCheckpoint(s,old,col,source,now)
    local ids=old.markers and old.markers[col] and old.markers[col][source]
    if not ids or #ids==0 then return end
    local at
    if col=='ledger' then
        at=old.localLedgerAt
        if not C.validScanAt(at,now) and old.lastScan and old.lastScan.ok then at=old.lastScan.at end
    end
    -- Old event scans had no dedicated success time. Infer only from actual
    -- original IDs for this observer, not scannedBy (also written by roster).
    if not C.validScanAt(at,now) then
        at=0
        local claims=old.claims and old.claims[col] or {}
        local function fromId(id)
            local observer,ts=id:match('^[LE]:([^:]+):(%d+):%d+$'); ts=tonumber(ts)
            if observer==source and C.validScanAt(ts,now) and ts>at then at=ts end
        end
        for _,id in ipairs(ids) do
            fromId(id)
            local claim=(claims[id] or {})[source]
            if claim then fromId(claim) end
            local canonical=resolve(s.aliases[col],id)
            claim=(s.claims[col][canonical] or {})[source]
            if claim then fromId(claim) end
        end
    end
    return {ids=C.copy(ids),at=at,observer=source}
end

local function newerCheckpoint(a,b)
    if not b then return true end
    if a.at~=b.at then return a.at>b.at end
    if b.native then return false end
    if #a.ids~=#b.ids then return #a.ids>#b.ids end
    return a.observer<b.observer
end

function C.accountJournal(db,s,old,source,now)
    s=initState(s); s.checkpoints=s.checkpoints or {}; s.imported=s.imported or {}
    s.observations=s.observations or {}; s.inferred=s.inferred or {}; s.legacyMarkers=s.legacyMarkers or {}
    s.ledgerCohorts=s.ledgerCohorts or {}
    local import=not s.skipLegacy and not s.imported[source]

    for _,col in ipairs({'ledger','events'}) do
        s.observations[col]=s.observations[col] or {}; s.inferred[col]=s.inferred[col] or {}
        s.legacyMarkers[col]=s.legacyMarkers[col] or {}
        importEvidence(db,s,import and old or {},col)
        if import then s.legacyMarkers[col][source]=legacyCheckpoint(s,old,col,source,now) end
        for _,candidate in pairs(s.legacyMarkers[col]) do
            if newerCheckpoint(candidate,s.checkpoints[col]) then
                local seen,valid={},true
                for _,id in ipairs(candidate.ids) do
                    local resolved=resolve(s.aliases[col],id)
                    if seen[resolved] or not (db[col][resolved] or s.observations[col][id]) then valid=false; break end
                    seen[resolved]=true
                end
                if valid then s.checkpoints[col]=candidate end
            end
        end
    end
    if import then
        s.imported[source]=true
        s.seq=math.max(s.seq,tonumber(old.seq) or 0)
        local at=old.lastScan and old.lastScan.ok and old.lastScan.at
        for _,candidate in pairs({old.localLedgerAt,old.bankScanAt,at}) do
            if C.validScanAt(candidate,now) and candidate>(s.bankScanAt or 0) then s.bankScanAt=candidate end
        end
        if old.lastGap and old.lastGap.at and (not s.lastGap or old.lastGap.at>s.lastGap.at) then s.lastGap=C.copy(old.lastGap) end
    end
    refreshLedgerEvidence(db,s)
    return s
end

function C.bankScanTime(db,s,now)
    local at=0
    local function take(v) if C.validScanAt(v,now) and v>at then at=v end end
    take(s.bankScanAt); take(s.localLedgerAt)
    if s.checkpoints and s.checkpoints.ledger then take(s.checkpoints.ledger.at) end
    if s.lastScan and s.lastScan.ok then take(s.lastScan.at) end
    for _,r in pairs(db.ledger) do take(r.seenAt) end
    if at>0 then s.bankScanAt=at; return at end
end
function C.money(db,now,copper,officer,confirmed)
    if type(copper)~='number' or copper<0 or copper~=math.floor(copper) then return end
    local last=db.bankMoney[#db.bankMoney]
    -- Only a later, explicit balance update can confirm an unchanged value
    -- after conflicting observations. Never redate the previous witness.
    if last and last.copper==copper and (not confirmed or not officer or now<=last.at) then return end
    local sequence
    if last and last.at==now then
        -- Unnumbered first reading is ordinal zero. Count any legacy suffix
        -- without editing it (an export may already reference those rows).
        sequence=0
        for i=#db.bankMoney,1,-1 do
            local row=db.bankMoney[i]
            if row.at~=now then break end
            sequence=sequence+1
            if row.sequence then sequence=sequence+row.sequence; break end
        end
        if sequence>65535 then return end
    end
    db.bankMoney[#db.bankMoney+1]={at=now,copper=copper,officer=officer,sequence=sequence}
end
