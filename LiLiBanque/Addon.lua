local C,S=LiLiBanque.Core,LiLiBanque.Sync
local A={guild='La Bande à Li Li',newLines=0,nextBank=0,nextQuery=0,nextRoster=0,nextEvents=0,nextInit=0}; LiLiBanque.Addon=A
-- Enum.PlayerInteractionType.GuildBanker = 10 (PlayerInteractionManagerConstantsDocumentation, Forever 1.60.1).
local GUILD_BANKER=10
local KINDS={deposit=true,withdraw=true,repair=true,withdrawForTab=true,buyTab=true,depositSummary=true}
local MONEY_UNCONFIRMED='Journal d’or : réponse non confirmée, relevé précédent conservé'
local floor=math.floor
local function shortError(err)
    local s=tostring(err==nil and '?' or err):gsub('^.-AddOns[/\\]LiLiBanque[/\\]',''):gsub('[\r\n]+',' ')
    if #s>180 then s=s:sub(1,177)..'...' end
    return s
end
A.shortError=shortError
local function pack(...) return {n=select('#',...),...} end
local function safe(fn,...)
    if type(fn)~='function' then return nil end
    local r=pack(pcall(fn,...))
    if not r[1] then A.lastApiError=shortError(r[2]); return nil end
    for i=2,r.n do if issecretvalue and issecretvalue(r[i]) then return nil end end
    return unpack(r,2,r.n)
end
A.safe=safe
local function now() return safe(GetServerTime) or safe(time) or 0 end
local function clock() return safe(GetTime) or now() end
A.now,A.clock=now,clock
local function printFR(s) if DEFAULT_CHAT_FRAME then DEFAULT_CHAT_FRAME:AddMessage('|cffffd100LiLiBanque|r : '..s) end end
A.print=printFR
local function info(name) return C_GuildInfo and C_GuildInfo[name] or _G[name] end
local function order(rows,newestFirst)
    if #rows<2 then return rows end
    local reverse=rows[1].ts>rows[#rows].ts or rows[1].ts==rows[#rows].ts and newestFirst
    if reverse then local o={}; for i=#rows,1,-1 do o[#o+1]=rows[i] end; return o end
    return rows
end
local function lines(n) return n..(n<2 and ' nouvelle ligne' or ' nouvelles lignes') end
function A.money(c)
    c=floor(tonumber(c) or 0)
    local g,s,cu=floor(c/10000),floor(c/100)%100,c%100
    local out={}
    if g>0 then out[#out+1]=g..' po' end
    if s>0 then out[#out+1]=s..' pa' end
    if cu>0 or #out==0 then out[#out+1]=cu..' pc' end
    return table.concat(out,' ')
end
-- Tolerant comparison for the guild name: case, spaces (incl. NBSP) and « à/a ».
function A.normalizeGuild(s)
    if type(s)~='string' then return nil end
    s=s:gsub('\194\160',' '):gsub('\226\128\175',' '):gsub('\195[\160\128\162\130]','a')
    s=s:lower():gsub('%s+',' '):gsub('^ ',''):gsub(' $','')
    return s
end
function A:inGuild()
    local raw=safe(GetGuildInfo,'player'); self.guildRead=raw
    return raw~=nil and A.normalizeGuild(raw)==A.normalizeGuild(self.guild)
end
function A:active()
    return self.db~=nil and self:inGuild()
end
local function uiState()
    if type(LiLiBanqueState)~='table' then LiLiBanqueState={} end
    return LiLiBanqueState
end
A.uiState=uiState

-- Errors are kept (short message) for /lili diag instead of being swallowed.
function A:capture(where,err)
    local e={msg=shortError(err),where=where,at=now()}
    self.lastError=e; self.errors=(self.errors or 0)+1
    local st=LiLiBanqueState; if type(st)=='table' then st.lastError=e end
    self.status='Erreur interne : '..e.msg
    if self.bankOpen and not self.reported then self.reported=true; printFR('erreur pendant le relevé : '..e.msg..' (/lili diag)')
    elseif self.errors==1 then printFR('erreur interne, détails avec /lili diag') end
    pcall(self.updateUI,self)
end
function A:guard(where,fn,...)
    local ok,err=pcall(fn,...)
    if not ok then self:capture(where,err) end
end

local function stockTabInfo(self,tab)
    if not self.db or safe(GetGuildInfo,'player')~=self.guild then return end
    local n=safe(GetNumGuildBankTabs)
    if type(n)~='number' or n<1 or n>8 or n~=floor(n)
        or type(tab)~='number' or tab<1 or tab>n or tab~=floor(tab) then return end
    return safe(GetGuildBankTabInfo,tab)
end
function A:stockAccess(tab,snapshot)
    local name,_,viewable=stockTabInfo(self,tab)
    return viewable==true and type(name)=='string' and name~=''
        and (not snapshot or snapshot.name==name)
end

function A:init()
    self.nextInit=clock()+5
    if not self:inGuild() then
        if self.guildRead then self.status='Autre guilde : « '..self.guildRead..' »'
        elseif safe(IsInGuild)==true then self.status='Infos de guilde pas encore reçues'
        else self.status='Pas dans la guilde La Bande à Li Li' end
        return
    end
    local name=safe(GetUnitName,'player',true)
    if not name then local first,last=safe(UnitName,'player'); if first then name=first..(last and last~='' and ' '..last or '') end end
    if not name or name=='' or name=='Unknown' then self.status='Nom du personnage pas encore disponible'; return end
    local db,_,err=C.init(LiLiBanqueDB,nil,self.guild)
    if not db then self.status=err; return end
    if db.guild~=self.guild then self.status='Données d’une autre guilde : relevé suspendu'; return end
    local state=uiState()
    local journal=C.accountJournal(db,LiLiBanqueJournal,state,name,now())
    LiLiBanqueDB,LiLiBanqueJournal=db,journal
    self.db,self.state,self.journal,self.name=db,state,journal,name
    db.stock=db.stock or {}
    if not self.last and state.lastScan then self.last=C.copy(state.lastScan) end
    if not self.sync then
        local registration=safe(C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix,S.PREFIX)
        self.prefixOK=registration==true or registration==0 or registration==1
        -- This guild authorizes all accessible tabs on the officer channel, not GUILD.
        local function stockAccess(tab,snapshot) return self:stockAccess(tab,snapshot) end
        self.sync=S.new(db,journal,name,self.guild,function(msg)
            if not self.prefixOK or not self:active() or not C_ChatInfo or not C_ChatInfo.SendAddonMessage then return 9 end
            return C_ChatInfo.SendAddonMessage(S.PREFIX,msg,'OFFICER')
        end,clock,now,{canShare=stockAccess,canRead=stockAccess,onConflict=function(tab,at)
            self:stockConflict(tab,at)
        end,onReceived=function()
            self.stockPeerUpdates=(self.stockPeerUpdates or 0)+1
            self:updateUI()
        end})
    end
    self.status='Prêt'; self:request(); self.sync:hello(); self:remind()
    if self.bankOpen then self:startStock() end
end
-- One short reminder per character per two hours, including /reloads.
function A:remind()
    if not self:active() or not self.state or self.state.reminderEnabled==false
        or safe(info('CanViewOfficerNote'))~=true or safe(InCombatLockdown)==true or safe(IsInInstance)==true then return end
    if not next(self.db.ledger) and #self.db.bankMoney==0 then return end
    local at=now(); local lastReminder=self.state.lastReminderAt
    if type(lastReminder)=='number' and at-lastReminder<7200 then return end
    local scan=C.bankScanTime(self.db,self.journal,at)
    local baseline=scan
    if not baseline then
        for _,m in ipairs(self.db.bankMoney) do
            if C.validScanAt(m.at,at) and (not baseline or m.at>baseline) then baseline=m.at end
        end
    end
    if not baseline then return end
    local day=tonumber(safe(date,'%w',at)) -- PC local time, Sunday=0
    if not day then return end
    local threshold=(day==3 or day==4) and 4*3600 or 12*3600
    if at-baseline<=threshold then return end
    local text=scan and ('Banque pas relevée depuis '..floor((at-scan)/3600)..' h') or 'Banque : dernier relevé du journal d’or inconnu'
    printFR(text..' : passe à la banque de guilde si tu peux, le journal d’or ne garde que les dernières lignes.')
    self.state.lastReminderAt=at
end
function A:noticeUpdate(t,restricted)
    if self.state.updateNoticeEnabled==false then return end
    local due=self.nextUpdateNotice
    if due and t<due then return end
    local version=self.sync:newerVersion(t,self.state.lastUpdateNotice)
    if not version then self.nextUpdateNotice=nil; return end
    if not due then self.nextUpdateNotice=t+5; return end -- Collect announcements before picking the highest.
    if restricted or not DEFAULT_CHAT_FRAME then return end
    printFR('Version plus récente détectée ('..version..'). Vérifie la mise à jour dans WowUp.')
    self.state.lastUpdateNotice=version
    self.nextUpdateNotice=t+120
end
-- Reason shown in chat and on the bank line when the addon cannot scan.
function A:inactiveReason()
    if not self:inGuild() then
        if self.guildRead then return 'inactif : guilde lue « '..self.guildRead..' », attendue « '..self.guild..' »' end
        if safe(IsInGuild)==true then return 'inactif : infos de guilde pas encore reçues, réessayez dans quelques secondes' end
        return 'inactif : aucune guilde lue par le jeu'
    end
    return 'inactif : '..(self.status or 'en attente')
end
function A:recordMoney(confirmed)
    if not self:active() then return end
    local copper=safe(GetGuildBankMoney)
    if type(copper)=='number' then C.money(self.db,now(),copper,self.name,confirmed); self.lastMoney=copper end
end
function A:startBankRequest()
    if not self:active() or not self.bankOpen then return end
    if not self.pending then
        self.pending=true; self.requestedAt=clock(); self.attempts=0; self.emptyAt=nil; self.unchangedMoney=nil
    end
    self.nextQuery=clock()+2; self.status='Relevé en cours…'
    local ok,err=pcall(QueryGuildBankLog,(MAX_GUILDBANK_TABS or 8)+1)
    if not ok then self.lastApiError=shortError(err); self:finish(false,'journal refusé par le jeu : '..shortError(err)) end
end
function A:request()
    if not self:active() then return end
    if self.bankOpen and not self.pending and clock()>=self.nextBank then self:startBankRequest() end
    if clock()>=self.nextRoster then self.nextRoster=clock()+10; safe(info('GuildRoster')) end
    if clock()>=self.nextEvents then self.nextEvents=clock()+30; safe(QueryGuildEventLog) end
end
function A:finish(ok,reason)
    self.pending=false; self.emptyAt=nil; self.unchangedMoney=nil; self.moneyUnconfirmed=nil; self.nextBank=clock()+30
    local last={at=now(),ok=ok,reason=reason,newLines=ok and self.newLines or 0,lines=self.lastCount or 0}
    self.last=last; if self.state then self.state.lastScan=C.copy(last) end
    self.status=ok and 'Prêt' or reason
    local text=ok and ('journal relevé, '..lines(self.newLines)..(self.lastMoney and ' (solde '..A.money(self.lastMoney)..')' or '')) or reason
    if not self.reported then self.reported=true; printFR(text)
    elseif ok and self.newLines>0 then printFR(text) end
    self:updateUI()
end
function A:finishUnchanged()
    -- Neither the saved time nor the shared officer scan time advances.
    self.pending=false; self.emptyAt=nil; self.unchangedMoney=nil; self.nextBank=clock()+30; self.newLines=0
    self.moneyUnconfirmed=true; self.status=MONEY_UNCONFIRMED
    self:updateUI()
end
function A:finishEmpty()
    local tabs=safe(GetNumGuildBankTabs)
    self.newLines=0; self.lastCount=0
    if self.db then C.scan(self.db,self.journal,'ledger',{},now(),self.name) end
    self:finish(false,tabs==0 and 'journal d’or vide (aucun onglet acheté)' or 'journal d’or vide ou non autorisé pour ce rang')
end
function A:gapText()
    local gaps=self.db and self.db.gaps or {}
    local gap=gaps[#gaps]; if not gap then return nil end
    local detail=self.journal and self.journal.lastGap
    local from=detail and detail.at==gap.at and detail.from
    local first=from and safe(date,'%d/%m %H:%M',from) or 'un relevé précédent de date inconnue'
    return 'des dépôts ont pu être perdus entre '..first..' et '..(safe(date,'%d/%m %H:%M',gap.at) or '?')..' : vérifiez sur le site.'
end
local function sameMoneyRows(previous,rows)
    if not previous or #previous~=#rows then return false end
    for i,r in ipairs(rows) do
        local old=previous[i]
        if r.kind~=old.kind or r.name~=old.name or r.copper~=old.copper then return false end
    end
    return true
end
function A:scanMoney()
    if not self:active() or not self.bankOpen or not self.pending then return end
    local n=safe(GetNumGuildBankMoneyTransactions)
    if type(n)~='number' or n<0 or n>1000 or n~=floor(n) then return self:finish(false,'journal illisible (droits ou cache)') end
    -- An answer to the item log can arrive first: wait a little before calling it empty.
    if n==0 then self.emptyAt=self.emptyAt or clock(); return end
    self.emptyAt=nil
    -- The shared event can expose a partial prefix or suffix. Never promote
    -- it to an overlap, a rollover, or a fresh scan. Keep the same bounded
    -- request alive for the actual reply, even after a character switch.
    local checkpoint=self.journal.checkpoints.ledger
    local minimum=self.journal.moneyWindowSize or #(self.journal.moneyRows or checkpoint and checkpoint.ids or {})
    if n<minimum then self.unchangedMoney=true; return end
    local rows={}; local at=now(); local skipped=0
    for i=1,n do
        local kind,name,copper,y,m,d,h=safe(GetGuildBankMoneyTransaction,i)
        if kind=='withdrawal' then kind='withdraw' end
        if type(kind)=='string' and not KINDS[kind] then
            -- buyRename/refundRename (Forever UI) and future types: outside the contract,
            -- skipped identically at every scan so the log alignment stays stable.
            skipped=skipped+1
        else
            -- Missing names are cached/invalid, except the anonymous system summary.
            if kind=='depositSummary' and not name then name='' end
            local ts,p=C.age(at,y,m,d,h)
            local r={id='validate',kind=kind,name=name,copper=copper,ts=ts,tsPrecision=p,source=self.name,seenAt=at}
            local valid=C.valid('ledger',r)
            -- Native ages can omit hours when a coarser positive unit is supplied.
            local completeAge=type(h)=='number' and h>=0 or h==nil and p>3600
            if not valid or not completeAge then
                self.attempts=(self.attempts or 0)+1
                local reason=not valid and 'nom pas encore chargé' or 'âge pas encore chargé'
                if self.attempts>=3 then return self:finish(false,'journal incomplet (ligne '..i..' : '..reason..')') end
                self.status='Journal incomplet, nouvel essai…'; self.nextQuery=clock()+2; self:updateUI(); return
            end
            r.id=nil; r.source=nil; r.seenAt=nil; rows[#rows+1]=r
        end
    end
    self.skipped=skipped; self.lastCount=#rows
    -- The item and gold logs emit the same unindexed event. An identical
    -- native window is no evidence of a new reply. Keep awaiting the gold log.
    if #rows==0 or sameMoneyRows(self.journal.moneyRows,rows) then self.unchangedMoney=true; return end
    local gap
    self.newLines,gap=C.scan(self.db,self.journal,'ledger',order(rows,false),at,self.name)
    self.journal.moneyRows=rows
    self.journal.moneyWindowSize=n -- includes unsupported native transaction kinds
    if C.validScanAt(at,at) then
        local goldScans=self.db.goldScans or {}
        goldScans[self.name]=math.max(goldScans[self.name] or 0,at)
        self.db.goldScans=goldScans
    end
    if gap then
        printFR('|cffff6060Attention : '..self:gapText()..'|r')
        safe(PlaySound,SOUNDKIT and SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON or 856)
    end
    self:recordMoney(); self.lastScan=at
    if self.newLines>0 and self.sync.q:size()<500 then self.sync:hello() else self.sync:bankScan() end
    self:finish(true)
end
function A:scanEvents()
    if not self:active() then return end
    local n=safe(GetNumGuildEvents); if type(n)~='number' or n<0 or n>1000 then return end
    local rows={}; local at=now()
    for i=1,n do
        local kind,p1,p2,rank,y,m,d,h=safe(GetGuildEventInfo,i)
        local actor,player='',p1
        if kind=='quit' then kind='leave' end
        if kind=='invite' or kind=='promote' or kind=='demote' or kind=='remove' then actor,player=p1,p2 end
        local ts,p=C.age(at,y,m,d,h)
        local r={id='validate',kind=kind,player=player,actor=actor,rank=rank,ts=ts,tsPrecision=p}
        if not C.valid('events',r) or h==nil then return end
        r.id=nil; rows[#rows+1]=r
    end
    local added=C.scan(self.db,self.journal,'events',order(rows,true),at,self.name)
    if added>0 and self.sync.q:size()<500 then self.sync:hello() end
end
function A:scanRoster()
    if not self:active() then return end
    local n=safe(GetNumGuildMembers,true); if type(n)~='number' or n<1 or n>2000 then return end
    local canNote=safe(info('CanViewOfficerNote'))==true; local members={}
    self.canNote=canNote
    for i=1,n do
        local name,rankName,rankIndex,level,_,_,note,officerNote,online,_,classFile=safe(GetGuildRosterInfo,i)
        if type(name)~='string' or type(level)~='number' or not classFile then return end
        members[name]={fullName=name,level=level,classFile=classFile,rankIndex=rankIndex,rankName=rankName,note=note or '',online=online==true}
        if canNote and type(officerNote)=='string' then members[name].officerNote=officerNote end
    end
    self.db.roster={scannedAt=now(),members=members}; self.db.scannedBy[self.name]=now()
end

-- Forever 1.60.1.71139: GuildBankUI queries the selected tab, and
-- GUILDBANKBAGSLOTS_CHANGED has no tab index. Never query a background tab here.
-- The 98 slots are a local GuildBankUI constant, not an exported global.
local STOCK_SLOTS=98
local STOCK_SPACING=1
local STOCK_DEBOUNCE=0.5
function A:stockSummary()
    local tabs,items,latest=0,0,nil
    for index,tab in pairs(self.db and self.db.stock or {}) do
        if self:stockAccess(index,tab) then
            tabs=tabs+1
            for _,slot in pairs(tab.slots or {}) do items=items+slot.count end
            if not latest or tab.scannedAt>latest then latest=tab.scannedAt end
        end
    end
    return tabs,items,latest
end
function A:stockText()
    if self.stockStatus then return self.stockStatus end
    local tabs,items=self:stockSummary()
    if tabs==0 then return 'Coffre : pas encore relevé' end
    return 'Coffre : '..tabs..(tabs==1 and ' onglet' or ' onglets')..', '..items..(items==1 and ' objet' or ' objets')
end
function A:finishStock(reason)
    self.stockScan=nil; self.stockDue=nil
    self.stockStatus=reason and ('Coffre : '..reason) or nil
    local result=reason and 'failure' or 'success'
    if self.stockManual or not self.stockReported[result] then printFR(self:stockText()) end
    self.stockManual=nil; self.stockReported[result]=true
    self:updateUI()
end
function A:startStock()
    if not self:active() or not self.bankOpen then return end
    if self.stockScan then return end
    self.stockScan={started=clock()}
    self.stockDue=clock()+STOCK_DEBOUNCE
    self.stockStatus='Coffre : relevé en cours…'
end
local function canRescanConflict(self,tab,at)
    local bank=_G.GuildBankFrame
    local s=self.db and self.db.stock[tab]
    return self.bankOpen and bank and bank.mode=='bank' and safe(bank.IsVisible,bank)==true
        and safe(GetCurrentGuildBankTab)==tab and s and s.scannedAt==at and self:stockAccess(tab,s)
end
function A:stockConflict(tab,at)
    -- The digest is a wakeup, not evidence. Do not open or select anything.
    if self.stockScan or now()<=at or not canRescanConflict(self,tab,at) then return end
    self:startStock()
    if self.stockScan then self.stockScan.conflictTab,self.stockScan.conflictAt=tab,at end
end
local function sameStock(a,b,slotsOnly)
    if not a or not b or (not slotsOnly and (a.name~=b.name or a.icon~=b.icon)) then return false end
    for i,s in pairs(a.slots) do
        local other=b.slots[i]
        if not other or s.item~=other.item or s.count~=other.count or s.name~=other.name or s.quality~=other.quality then return false end
    end
    for i in pairs(b.slots) do if not a.slots[i] then return false end end
    return true
end
function A:observeStockTab(t)
    local selected=safe(GetCurrentGuildBankTab)
    if selected~=self.stockTab then
        if self.stockTab then self.stockSwitched=true end
        self.stockTab=selected; self.stockObserved=nil
        -- A selection change voids the prior query, event and empty confirmation.
        -- Schedule the newly displayed tab even if no slot event arrived yet.
        if self.stockScan and self.stockScan.pending then self.stockScan=nil end
        if not self.stockScan then self:startStock(); self.stockDue=t end
    end
    return selected
end
function A:stockChanged()
    if not self:active() or not self.bankOpen then return end
    local t=clock(); self:observeStockTab(t)
    self:startStock()
    local scan=self.stockScan
    if not scan.pending then self.stockDue=t+STOCK_DEBOUNCE
    elseif scan.issued and not scan.confirmAt then
        -- A movement or a native tab selection may generate this signal. It
        -- can only trigger a read after our own query of that same selection.
        scan.readAt=t+STOCK_DEBOUNCE
    end
end
function A:queryStock(scan,tab)
    local _,_,viewable=stockTabInfo(self,tab)
    if viewable~=true then return self:finishStock('onglet non visible pour ce rang ; relevé précédent conservé') end
    -- Unindexed events can come from another tab. Keep the pre-query content
    -- (or our last reading within this continuous selection) to detect a
    -- stale yet fully readable cache without trusting the event's origin.
    if not scan.secondEmpty and scan.conflictTab then
        scan.baseline=self:readStock(tab) -- only a demonstrable post-query change can resolve a conflict
    elseif not scan.secondEmpty and (self.db.stock[tab] or self.stockSwitched) then
        scan.baseline=self.stockObserved or self:readStock(tab)
    end
    scan.pending=tab; scan.askedAt=clock(); scan.readAt=nil; scan.issued=false
    self.stockNextQuery=scan.askedAt+STOCK_SPACING
    local ok,err=pcall(QueryGuildBankTab,tab)
    scan.issued=ok -- synchronous signals inside Query are not post-query responses
    if not ok then
        self.lastApiError=shortError(err)
        self:finishStock('relevé refusé par le jeu ; relevé précédent conservé')
    end
end
function A:stockTabsChanged()
    if not self:active() or not self.bankOpen then return end
    local meta=self.stockMeta; local n=safe(GetNumGuildBankTabs)
    if not meta or n~=#meta then self.stockRefresh=true; return end
    for tab=1,n do
        local name,icon,viewable=safe(GetGuildBankTabInfo,tab)
        local old=meta[tab]
        if name~=old.name or icon~=old.icon or viewable~=old.viewable then self.stockRefresh=true; return end
    end
end
function A:readStock(tab)
    local name,icon,viewable=stockTabInfo(self,tab)
    if viewable~=true then return nil,'onglet non visible pour ce rang' end
    if type(icon)=='string' then icon=safe(GetFileIDFromPath,icon) end
    if type(name)~='string' or name=='' or type(icon)~='number' or icon<=0 or icon~=floor(icon) then
        return nil,'nom ou icône de l’onglet pas encore chargé'
    end
    local slots={}; local items=0
    for i=1,STOCK_SLOTS do
        -- Distinguish a genuinely empty slot from an API failure; do not erase
        -- the last complete snapshot on a denied/secret/broken response.
        local ok,texture,n,_,_,quality=pcall(GetGuildBankItemInfo,tab,i)
        if not ok then self.lastApiError=shortError(texture); return nil,'emplacements illisibles' end
        if issecretvalue and (issecretvalue(texture) or issecretvalue(n) or issecretvalue(quality)) then
            return nil,'emplacements masqués par le jeu'
        end
        local link=safe(GetGuildBankItemLink,tab,i)
        if texture or n and n>0 or link then
            local item=type(link)=='string' and link:match('|H(item:[^|]+)|h')
            local itemName=type(link)=='string' and link:match('|h%[(.-)%]|h')
            if not item or not item:match('^item:%d+[:%d%-]*$') or not itemName or itemName==''
                or type(n)~='number' or n<1 or n>1000 or n~=floor(n)
                or type(quality)~='number' or quality~=floor(quality) or quality<0 or quality>8 then
                return nil,'objet pas encore chargé (emplacement '..i..')'
            end
            slots[i]={item=item,count=n,name=itemName,quality=quality}; items=items+n
        end
    end
    return {name=name,icon=icon,scannedAt=now(),scannedBy=self.name,slots=slots},items
end
function A:tickStock(t)
    local conflict=self.stockScan
    if conflict and conflict.conflictTab then
        if not canRescanConflict(self,conflict.conflictTab,conflict.conflictAt) then
            self.stockScan=nil; self.stockDue=nil; self.stockStatus=nil
        elseif t-conflict.started>=12 then
            return self:finishStock(conflict.pendingReason or 'conflit non confirmé ; relevé précédent conservé')
        end
    end
    local selected=self:observeStockTab(t)
    if self.stockRefresh and not self.stockScan then
        self.stockRefresh=nil; self:startStock()
    end
    local scan=self.stockScan
    if not scan or t<self.stockDue then return end
    if not scan.pending then
        if t<(self.stockNextQuery or 0) then return end
        local n=safe(GetNumGuildBankTabs)
        if type(n)=='number' and n>=0 and n<=8 and n==floor(n) then
            local meta,visible,unknown={},0,false
            self.stockBought=n
            for tab=1,n do
                local name,icon,viewable=safe(GetGuildBankTabInfo,tab)
                meta[tab]={name=name,icon=icon,viewable=viewable}
                if viewable==true then visible=visible+1 elseif viewable~=false then unknown=true end
            end
            self.stockMeta=meta; self.stockVisible=not unknown and visible or nil; self.stockRefresh=nil
            if n==0 then return self:finishStock('aucun onglet acheté') end
            if not unknown and visible==0 then return self:finishStock('aucun onglet visible pour ce rang') end
            local tab=meta[selected]
            if tab and tab.viewable==true then return self:queryStock(scan,selected) end
            if tab and tab.viewable==false then return self:finishStock('onglet non visible pour ce rang') end
        end
        if t-scan.started>=10 then return self:finishStock('droits ou onglets pas encore reçus après 10 s') end
        self.stockDue=t+STOCK_SPACING; return
    end
    local tab=scan.pending
    if selected~=tab then return end
    if scan.confirmStockAt and t>=scan.confirmStockAt and not scan.readAt then
        scan.confirmStockAt=nil; scan.secondStock=true
        return self:queryStock(scan,tab)
    end
    if scan.confirmAt and t>=scan.confirmAt then
        scan.confirmAt=nil; scan.secondEmpty=true
        return self:queryStock(scan,tab)
    end
    if scan.readAt and t>=scan.readAt then
        local snapshot,items=self:readStock(tab)
        local old=self.db.stock[tab]
        local unchanged=sameStock(snapshot,old)
        if unchanged and not scan.conflictTab then
            self.stockObserved=snapshot
            return self:finishStock()
        elseif snapshot and (scan.conflictTab and (unchanged or not scan.baseline)
            or old and sameStock(snapshot,scan.baseline) and (scan.conflictTab or not sameStock(snapshot,old,true))) then
            -- A stale cache (even nonempty) cannot replace a confirmed stock.
            -- Wait for another signal for the same pending query.
            scan.readAt=nil
            scan.pendingReason='cache inchangé ; relevé précédent conservé'
            self.stockStatus='Coffre : '..scan.pendingReason
            self:updateUI(); return
        elseif snapshot and items>0 and not old and not scan.secondStock and sameStock(snapshot,scan.baseline,true) then
            -- After switching tabs, an event from the previous selection can
            -- expose a stale full cache even on the first visit by this peer.
            -- Accept a real change immediately, or wait for a separate query
            -- and post-query signal, never two wakeups for the same query.
            scan.readAt=nil; scan.confirmStockAt=scan.confirmStockAt or t+STOCK_SPACING
            scan.pendingReason='contenu non confirmé ; aucun relevé enregistré'
            self.stockStatus='Coffre : '..scan.pendingReason
            self:updateUI(); return
        elseif snapshot and items==0 and not scan.secondEmpty and (not old or old.name~=snapshot.name or next(old.slots)) then
            -- All nil getters can also mean a cold cache. A first empty read
            -- could erase a peer's stock too: require a second query and event.
            scan.readAt=nil; scan.confirmAt=t+STOCK_SPACING
            scan.pendingReason='onglet vide non confirmé'..(old and ' ; relevé précédent conservé' or ' ; aucun relevé enregistré')
            self.stockStatus='Coffre : '..scan.pendingReason
            self:updateUI(); return
        elseif snapshot then
            if old and type(old.scannedAt)=='number' and old.scannedAt>=snapshot.scannedAt then
                return self:finishStock('relevé aussi récent ou plus récent déjà disponible')
            end
            self.db.stock[tab]=snapshot; self.stockObserved=snapshot
            if self.sync and self.sync.stockUpdated then self.sync:stockUpdated(tab) end
            return self:finishStock()
        else scan.pendingReason=items; scan.readAt=t+STOCK_SPACING end
    end
    if t-scan.askedAt>=10 then
        self:finishStock(scan.pendingReason or 'données non reçues après 10 s ; relevé précédent conservé')
    end
end

-- Object logs are only observed when the player opens the native item log.
-- Forever d9c22e32: opening Log mode or clicking a tab while in that mode
-- queries that tab. GUILDBANKLOG_UPDATE only redraws the native log, has no
-- tab payload and is shared with gold; it cannot confirm an object reply.
local ITEM_JOURNAL_LIMIT,ITEM_JOURNAL_SECONDS,ITEM_JOURNAL_INTERVAL=1000,8,0.5
local ITEM_JOURNAL_EXPORT_LIMIT=100
local ITEM_KINDS={deposit=true,withdraw=true,move=true}
local function integer(n,min,max)
    return type(n)=='number' and n>=min and n<=max and n==floor(n)
end
local function journalText(s,max)
    return type(s)=='string' and #s>0 and #s<=max and not s:find('[|%c]')
end
local function journalItem(link)
    if type(link)~='string' or #link>512 then return end
    local inner=link:match('^|c%x%x%x%x%x%x%x%x(|H.*)$')
        or link:match('^|cn[%w_]+:(|H.*)$') or link
    local item,label=inner:gsub('|r$',''):match('^|H(item:%d+[:%d%-]*)|h%[([^|]+)%]|h$')
    if item and #item<=240 and (item:match('^item:%d+$') or item:match('^item:%d+:'))
        and journalText(label,240) then return item,label end
end
local function sameItemMovement(r,s)
    return type(s)=='table' and r.kind==s.kind and r.actor==s.actor and r.item==s.item and r.label==s.label
        and r.count==s.count and r.source==s.source and r.destination==s.destination
end
local function sameWindow(a,b,withAges)
    if not a or not b or #a~=#b then return false end
    for i,r in ipairs(a) do
        local s=b[i]
        if not sameItemMovement(r,s) or withAges and (r.years~=s.years or r.months~=s.months or r.days~=s.days or r.hours~=s.hours) then
            return false
        end
    end
    return true
end
local function itemWindowShift(rows,previous)
    -- Native item rows are newest first. A coherent preloaded window which
    -- prepends entries to the previous window can be observed without claiming
    -- a new server response. Take the longest overlap, not any matching tail.
    if not rows or not previous or #rows<#previous or sameWindow(rows,previous) then return end
    for offset=1,#rows-1 do
        local n=#rows-offset
        if n<=#previous and (#rows==#previous or n==#previous) then
            local matches=true
            for i=1,n do if not sameItemMovement(rows[offset+i],previous[i]) then matches=false; break end end
            if matches then return offset end
        end
    end
end
local function itemAgeDropped(r,s)
    local recent,older=r.days*24+r.hours,s.days*24+s.hours
    if r.years==s.years and r.months==s.months then return recent<older end
    -- Require a definite drop across calendar units of variable length.
    return recent+(r.years*366+r.months*31)*24 < older+(s.years*365+s.months*28)*24
end
local function itemAgeRotation(rows,baseline)
    -- These are the same ordered native rows by fingerprint. Compare their
    -- reported ages, never the apparent dates of a cache read at different times.
    local found,kept=false,0
    for i,row in ipairs(rows) do
        local exportable=row.kind~='move'
        if exportable then kept=kept+1 end
        if itemAgeDropped(row,baseline[i]) then
            if exportable and kept<=ITEM_JOURNAL_EXPORT_LIMIT then return true,true end
            found=true
        end
    end
    return found,false
end
function A:itemJournalTab(tab)
    local name,_,viewable=stockTabInfo(self,tab)
    if viewable==false then return nil,'denied' end
    if viewable~=true or not journalText(name,240) then return nil,'unknown' end
    return name
end
local function localItemJournal(self,tab,name)
    local journals=self.state and self.state.itemJournal
    local s=type(journals)=='table' and journals[tab]
    if type(s)=='table' and s.guild==self.guild and s.character==self.name and s.name==name
        and integer(s.observedAt,1,4102444800) and type(s.rows)=='table' and #s.rows>0 then return s end
end
function A:itemJournalView(tab)
    local name,reason=self:itemJournalTab(tab)
    if not name then return nil,reason end
    local s=localItemJournal(self,tab,name)
    return s,s and 'read' or 'unread'
end
local function savedItemJournal(self,tab,name)
    local journals=self.db.itemJournal
    local snap=type(journals)=='table' and journals[tab]
    if type(snap)=='table' and snap.name==name and type(snap.rows)=='table'
        and integer(snap.observedAt,1,4102444800) then return snap end
end
local function recordItemJournalExport(self,tab,name,observedAt,rows,localPrevious,exportAgeRotation)
    if not integer(observedAt,1,4102444800) then return end
    -- Preserve native positions, never the identity, item or tabs of a move.
    -- Stop the mask at the same bound as the projected rows.
    local out,first,order={},nil,{}
    for i,r in ipairs(rows) do
        order[i]=r.kind=='deposit' and 'D' or r.kind=='withdraw' and 'W' or '.'
        if r.kind=='deposit' or r.kind=='withdraw' then
            first=first or i
            out[#out+1]={kind=r.kind,actor=r.actor,item=r.item,label=r.label,count=r.count,
                years=r.years,months=r.months,days=r.days,hours=r.hours}
            if #out==ITEM_JOURNAL_EXPORT_LIMIT then break end
        end
    end
    local previous=savedItemJournal(self,tab,name)
    if #out==0 then return end
    if previous and sameWindow(out,previous.rows) and not exportAgeRotation then
        -- The same web contents can represent a new occurrence if a deposit or
        -- withdrawal now sits before the native overlap. Moves alone aren't proof.
        local shift=localPrevious and localPrevious.observedAt>=previous.observedAt and itemWindowShift(rows,localPrevious.rows)
        if not shift or first>shift then return end
    end
    if type(self.db.itemJournal)~='table' then self.db.itemJournal={} end
    -- Replace a whole immutable entry; the frame-sliced export can retain this version.
    self.db.itemJournal[tab]={name=name,observedAt=observedAt,rows=out,nativeOrder=table.concat(order)}
end
function A:readItemJournal(tab)
    local n=safe(GetNumGuildBankTransactions,tab)
    -- Even a real zero is indistinguishable from a cold cache or denied log.
    if not integer(n,1,ITEM_JOURNAL_LIMIT) then return end
    local rows={}
    for i=1,n do
        local kind,actor,link,count,src,dst,y,m,d,h=safe(GetGuildBankTransaction,tab,i)
        local item,label=journalItem(link)
        -- Blizzard's item log renders missing character names as UNKNOWN.
        if actor==nil or actor=='' then actor='Inconnu' end
        -- TimeUtil.GetRecentTimeDate treats absent units the same as zero.
        if y==nil then y=0 end; if m==nil then m=0 end; if d==nil then d=0 end; if h==nil then h=0 end
        if not ITEM_KINDS[kind] or not journalText(actor,160) or not item or not integer(count,1,1e9)
            or not integer(y,0,1e9) or not integer(m,0,1e9) or not integer(d,0,1e9) or not integer(h,0,1e9) then return end
        if kind=='move' then
            if not integer(src,1,8) or not integer(dst,1,8) or (src~=tab and dst~=tab) then return end
        elseif kind=='deposit' then src,dst=nil,tab
        else src,dst=tab,nil end
        rows[i]={kind=kind,actor=actor,item=item,label=label,count=count,source=src,destination=dst,
            years=y,months=m,days=d,hours=h}
    end
    return rows
end
local function nativeItemTab(self)
    local bank=_G.GuildBankFrame
    if self.bankOpen and bank and bank.mode=='log' and safe(bank.IsVisible,bank)==true then
        return safe(GetCurrentGuildBankTab)
    end
end
function A:observeItemJournalQuery(tab)
    if tab~=nativeItemTab(self) or not self.state then return end
    local name=self:itemJournalTab(tab)
    if not name then return end
    local t=clock()
    local baseline=self:readItemJournal(tab)
    local previous=localItemJournal(self,tab,name)
    -- A shorter window might be valid, but might also be a truncated cache.
    -- Preserve known rows when the client cannot disambiguate those cases.
    -- A first read or a demonstrable advance may observe a native window
    -- already in cache. So can a matching legacy local window, but only to
    -- bootstrap an export after confirming it again with fresh native reads.
    -- Otherwise require a coherent change after the query.
    local advanced=previous and itemWindowShift(baseline,previous.rows)
    local shared=savedItemJournal(self,tab,name)
    -- An alt may have no local history. A confirmed account export is still
    -- a lower bound on the native size, not a local view for this character.
    -- Count move positions too, but never require as many *projected* rows:
    -- a new move may legitimately displace a deposit in a full window.
    local minimum=shared and #shared.rows or 0
    if shared and type(shared.nativeOrder)=='string' and #shared.nativeOrder<=ITEM_JOURNAL_LIMIT then
        minimum=math.max(minimum,#shared.nativeOrder)
    end
    local bootstrap=previous and not shared and sameWindow(baseline,previous.rows)
    self.itemLogRead={tab=tab,name=name,baseline=baseline,allowBaseline=not previous or advanced or bootstrap,
        minRows=math.max(minimum,baseline and #baseline or 0,previous and #previous.rows or 0),
        due=t+ITEM_JOURNAL_INTERVAL,expires=t+ITEM_JOURNAL_SECONDS}
end
function A:tickItemJournal(t)
    local read=self.itemLogRead
    if not read then return end
    local tab=read.tab
    if t>=read.expires or nativeItemTab(self)~=tab or self:itemJournalTab(tab)~=read.name then
        self.itemLogRead=nil; return
    end
    if t<read.due then return end
    read.due=t+ITEM_JOURNAL_INTERVAL
    local rows=self:readItemJournal(tab)
    if not rows or #rows<read.minRows then read.candidate=nil; return end
    local ageRotation,exportAgeRotation
    if sameWindow(rows,read.baseline) then
        ageRotation,exportAgeRotation=itemAgeRotation(rows,read.baseline)
        if not read.allowBaseline and not ageRotation then read.candidate=nil; return end
    end
    if not sameWindow(rows,read.candidate,ageRotation) then read.candidate=rows; return end
    self.itemLogRead=nil
    if nativeItemTab(self)~=tab or self:itemJournalTab(tab)~=read.name then return end
    local previous=localItemJournal(self,tab,read.name)
    local observedAt=now()
    recordItemJournalExport(self,tab,read.name,observedAt,rows,previous,exportAgeRotation)
    if not ageRotation and previous and sameWindow(rows,previous.rows) then return end
    if type(self.state.itemJournal)~='table' then self.state.itemJournal={} end
    self.state.itemJournal[tab]={guild=self.guild,character=self.name,name=read.name,observedAt=observedAt,rows=rows}
    self:updateUI()
end

-- Bank opening: several signals (legacy event, interaction manager, frame OnShow),
-- because Blizzard_GuildBankUI is LoadOnDemand and GuildBankFrame may not exist yet.
function A:hookBankFrame()
    local bank=_G.GuildBankFrame
    if not bank or self.hooked or not bank.HookScript then return end
    self.hooked=true
    bank:HookScript('OnShow',function() A:guard('GuildBankFrame:OnShow',A.bankOpened,A,'cadre') end)
    bank:HookScript('OnHide',function() A:guard('GuildBankFrame:OnHide',A.bankClosed,A) end)
    if type(hooksecurefunc)=='function' and type(QueryGuildBankLog)=='function' then
        safe(hooksecurefunc,'QueryGuildBankLog',function(tab) A:guard('Journal d’objets',A.observeItemJournalQuery,A,tab) end)
    end
end
function A:bankOpened(via)
    self:hookBankFrame()
    if LiLiBanque.UI then LiLiBanque.UI.attach() end
    if self.bankOpen then return end
    self.bankOpen=true; self.openedVia=via; self.reported=false; self.pending=false; self.nextBank=0
    self.stockReported={}; self.stockManual=nil; self.moneyUnconfirmed=nil
    if not self.db then self:init() end
    if not self:active() then self.reported=true; printFR(self:inactiveReason()); self:updateUI(); return end
    self:recordMoney(); self:request(); self:startStock(); self:updateUI()
end
function A:bankClosed()
    if not self.bankOpen then return end
    self.itemLogRead=nil
    if self.pending then
        if self.unchangedMoney then self:finishUnchanged()
        else self.pending=false; self.status='Banque fermée avant la réponse du journal' end
    end
    if self.stockScan then
        local detail=self.stockScan.pendingReason
        self:finishStock('banque fermée avant la fin du relevé'..(detail and ' — '..detail or ' ; relevé précédent conservé'))
    end
    self.stockDue=nil; self.stockRefresh=nil; self.stockTab=nil; self.stockSwitched=nil; self.stockNextQuery=nil; self.stockObserved=nil
    self.bankOpen=false; self:updateUI()
end
function A:scanNow()
    if not self.db then self:init() end
    if not self:active() then printFR(self:inactiveReason()); return end
    if not self.bankOpen then self:request(); printFR('ouvrez la banque de guilde pour relever le journal d’or.'); return end
    self.stockManual=true
    self.reported=false; self.pending=false; self.nextBank=0; self:request(); self:startStock()
end
function A:tick()
    local t=clock()
    if not self.db and t>=self.nextInit then self:init() end
    local refresh=not self.nextUI or t>=self.nextUI
    if refresh then self.nextUI=t+(LiLiBanque.UI and LiLiBanque.UI.isShown() and 1 or 5); self:updateUI() end
    self:tickItemJournal(t)
    if not self:active() then return end
    -- Forever addons report the broad restriction flag even outside instances.
    -- Respect actual lockdown unconditionally, and let the send result decide in the open world.
    local inRestrictedContext=safe(IsInInstance)==true or safe(InCombatLockdown)==true
    local locked=safe(C_ChatInfo and C_ChatInfo.InChatMessagingLockdown)==true
        or inRestrictedContext and safe(C_ChatInfo and C_ChatInfo.AreOutgoingAddonChatMessagesRestricted)==true
    self.sync:tick(t,locked)
    self:remind()
    if refresh then self:noticeUpdate(t,inRestrictedContext) end
    if self.bankOpen then
        self:tickStock(t)
        if self.pending then
            if self.emptyAt and not self.journal.moneyRows and t-self.emptyAt>=3 then self:finishEmpty()
            elseif t-(self.requestedAt or t)>=10 then
                if self.unchangedMoney then self:finishUnchanged()
                elseif self.emptyAt then self:finishEmpty()
                else self:finish(false,'journal non reçu après 10 s (droits ou serveur)') end
            elseif t>=self.nextQuery then self:startBankRequest() end
        elseif t>=self.nextBank then self:startBankRequest() end
    end
end
function A:updateUI()
    if LiLiBanque.UI then LiLiBanque.UI.refresh() end
end

local function yesno(v) return v and 'oui' or 'non' end
function A:diagLines()
    local out={}
    local version,build,_,toc=safe(GetBuildInfo)
    out[#out+1]='LiLiBanque '..C.VERSION..' ; client '..tostring(version)..' ('..tostring(build)..'), interface '..tostring(toc)
    local inGuild=self:inGuild()
    out[#out+1]='Guilde lue : '..(self.guildRead and '« '..self.guildRead..' »' or 'aucune')..' ; attendue « '..self.guild..' » ; '
        ..(self.guildRead==self.guild and 'identique' or inGuild and 'équivalente' or 'différente')
    out[#out+1]='Actif : '..yesno(self:active())..' ; perso '..tostring(self.name)..' ; état : '..tostring(self.status or 'en attente')
    local bank=_G.GuildBankFrame
    local loaded=C_AddOns and C_AddOns.IsAddOnLoaded and safe(C_AddOns.IsAddOnLoaded,'Blizzard_GuildBankUI')
    out[#out+1]='Banque ouverte : '..yesno(self.bankOpen)..(self.openedVia and ' (signal : '..self.openedVia..')' or '')
        ..' ; GuildBankFrame : '..(bank and 'chargé' or 'absent')..(bank and bank.IsShown and (bank:IsShown() and ', affiché' or ', caché') or '')
        ..' ; Blizzard_GuildBankUI chargé : '..yesno(loaded)..' ; onglets achetés : '..tostring(safe(GetNumGuildBankTabs))
    local savedTabs,_,stockAt=self:stockSummary()
    out[#out+1]='Coffre : '..tostring(self.stockBought or safe(GetNumGuildBankTabs) or '?')..' achetés, '
        ..tostring(self.stockVisible or '?')..' visibles, '..savedTabs..' relevés ; '..self:stockText()
    out[#out+1]='Dernier relevé du coffre : '..(stockAt and (safe(date,'%d/%m %H:%M',stockAt) or '?') or 'jamais')
        ..' ; relevés reçus entre officiers : '..(self.stockPeerUpdates or 0)
    local last=self.last
    out[#out+1]='Journal d’or : '..(last and ((last.ok and 'relevé, ' or 'échec, ')..last.lines..' lignes lues, '..last.newLines..' nouvelles'..(last.reason and ' — '..last.reason or '')) or 'pas encore relevé')
        ..(self.skipped and self.skipped>0 and ' ; '..self.skipped..' lignes hors contrat ignorées' or '')
    out[#out+1]='Notes d’officier lisibles : '..yesno(safe(info('CanViewOfficerNote'))==true)..' ; retrait d’or autorisé : '..yesno(safe(CanWithdrawGuildBankMoney)==true)
    local sync=self.sync
    out[#out+1]='Synchro : préfixe '..yesno(self.prefixOK)..' ; file '..(sync and sync.q:size() or 0)..(sync and sync.q.blocked and ' (en pause)' or '')
        ..' ; reçus '..(sync and sync.transferred or 0)
    if sync and sync.q.lastError then
        local code=tonumber(sync.q.lastError)
        out[#out+1]='Transport : '..(sync.q.fault and 'envoi refusé' or 'dernier envoi en échec')
            ..(code and ' (code '..code..')' or '')..(sync.q.overflow and ' ; file saturée' or '')
    elseif sync and sync.q.overflow then out[#out+1]='Transport : file saturée' end
    if sync then
        local seen=sync:officersSeen()
        out[#out+1]='Officiers vus (15 min) : '..#seen
        for _,peer in ipairs(seen) do out[#out+1]='  '..peer.name..' : '..(peer.version or 'version inconnue') end
        if sync.lastSync then out[#out+1]='Dernier ajout reçu : il y a '..math.floor(clock()-sync.lastSync)..' s' end
    end
    if self.db then
        local _,ids=LiLiBanque.Wire.digest(self.db.ledger)
        local members=0; for _ in pairs(self.db.roster and self.db.roster.members or {}) do members=members+1 end
        out[#out+1]='Données : '..#ids..' lignes d’or, '..#self.db.gaps..' trous, roster '..members..' membres'
    end
    local shared=self.db and self.journal and C.bankScanTime(self.db,self.journal,now())
    out[#out+1]='Dernier journal connu (officiers) : '..(shared and (safe(date,'%d/%m %H:%M',shared) or '?') or 'inconnu')
        ..' ; rappel '..(self.state and self.state.reminderEnabled==false and 'désactivé' or 'activé')
    out[#out+1]='Dernier trou : '..(self:gapText() or 'aucun')
    local e=self.lastError or type(LiLiBanqueState)=='table' and LiLiBanqueState.lastError
    out[#out+1]='Dernière erreur Lua : '..(e and (e.msg..' ['..tostring(e.where)..']'..(e.at and e.at>0 and safe(date,'%d/%m %H:%M',e.at) and ' le '..safe(date,'%d/%m %H:%M',e.at) or '')) or 'aucune')
    out[#out+1]='Dernière erreur d’API : '..(self.lastApiError or 'aucune')
    return out
end
function A:diag() for _,l in ipairs(self:diagLines()) do printFR(l) end end

function A:command(text)
    local raw=(text or ''):match('^%s*(.-)%s*$')
    local cmd=raw:lower()
    if cmd=='' or cmd=='ouvrir' or cmd=='show' then if LiLiBanque.UI then LiLiBanque.UI.toggle() end
    elseif cmd=='rappel on' or cmd=='rappel off' then
        uiState().reminderEnabled=cmd=='rappel on'
        printFR('rappel de passage '..(uiState().reminderEnabled and 'activé' or 'désactivé')..' pour ce personnage.')
    elseif cmd=='rappel' or cmd:match('^rappel%s') then printFR('/lili rappel on|off : rappel de passage pour ce personnage')
    elseif cmd=='maj on' or cmd=='maj off' then
        local enabled=cmd=='maj on'
        uiState().updateNoticeEnabled=enabled
        printFR('rappel de mise à jour '..(enabled and 'activé' or 'désactivé')..' pour ce personnage.')
    elseif cmd=='maj' or cmd:match('^maj%s') then printFR('/lili maj on|off : rappel de mise à jour pour ce personnage')
    elseif cmd=='diag' then self:diag()
    elseif cmd=='scan' or cmd=='relever' then self:scanNow()
    elseif cmd=='export' or cmd=='exporter' then if LiLiBanque.UI then LiLiBanque.UI.show(); LiLiBanque.UI.startExport() end
    elseif cmd=='status' or cmd=='etat' or cmd=='état' then
        local _,ids=LiLiBanque.Wire.digest(self.db and self.db.ledger or {})
        printFR(C.VERSION..' — '..(self.status or 'En attente')..' ; '..#ids..' lignes ; file '..(self.sync and self.sync.q:size() or 0)..'.')
    elseif cmd=='reset' then self.confirmUntil=clock()+30; printFR('effacement local uniquement. Sauvegardez le fichier avant. Confirmez sous 30 s : /lili reset CONFIRMER')
    elseif raw=='reset CONFIRMER' then
        if self.confirmUntil and clock()<=self.confirmUntil then
            local st=uiState()
            LiLiBanqueDB=nil; LiLiBanqueJournal={skipLegacy=true}
            LiLiBanqueState={ui=st.ui,reminderEnabled=st.reminderEnabled,lastReminderAt=st.lastReminderAt,
                updateNoticeEnabled=st.updateNoticeEnabled,lastUpdateNotice=st.lastUpdateNotice}
            self.db=nil; self.state=nil; self.journal=nil; self.sync=nil; self.confirmUntil=nil; self.last=nil
            self.stockScan=nil; self.stockDue=nil; self.stockRefresh=nil; self.stockStatus=nil; self.stockManual=nil
            self.stockTab=nil; self.stockSwitched=nil; self.stockNextQuery=nil; self.stockObserved=nil
            self.stockBought=nil; self.stockVisible=nil; self.stockMeta=nil
            self.itemLogRead=nil; self.unchangedMoney=nil; self.moneyUnconfirmed=nil
            self:init(); printFR('données locales réinitialisées. Les autres officiers pourront les resynchroniser.')
        else printFR('confirmation expirée : /lili reset') end
    else
        printFR('/lili : fenêtre ; /lili diag : diagnostic ; /lili scan : relever (banque ouverte) ; /lili export : export pour le site ; /lili rappel on|off : rappel de passage ; /lili maj on|off : rappel de mise à jour ; /lili reset : effacer les données locales')
    end
    self:updateUI()
end
function A:onEvent(event,...)
    if event=='PLAYER_LOGIN' then
        printFR('version '..C.VERSION..' chargée — /lili')
        self:init(); self:hookBankFrame()
    elseif event=='ADDON_LOADED' then
        if ...=='Blizzard_GuildBankUI' then
            self:hookBankFrame()
            local bank=_G.GuildBankFrame
            if self.bankOpen or bank and bank.IsShown and bank:IsShown() then self:bankOpened('chargement') end
        end
    elseif event=='PLAYER_GUILD_UPDATE' then
        if not self.db then self:init() end
        if not self:inGuild() then self.itemLogRead=nil end
        self:updateUI()
    elseif event=='GUILDBANKFRAME_OPENED' then self:bankOpened('événement')
    elseif event=='GUILDBANKFRAME_CLOSED' then self:bankClosed()
    elseif event=='PLAYER_INTERACTION_MANAGER_FRAME_SHOW' then
        local kind=...; local want=Enum and Enum.PlayerInteractionType and Enum.PlayerInteractionType.GuildBanker or GUILD_BANKER
        if kind==want then self:bankOpened('interaction') end
    elseif event=='PLAYER_INTERACTION_MANAGER_FRAME_HIDE' then
        local kind=...; local want=Enum and Enum.PlayerInteractionType and Enum.PlayerInteractionType.GuildBanker or GUILD_BANKER
        if kind==want then self:bankClosed() end
    elseif event=='GUILDBANKBAGSLOTS_CHANGED' then self:stockChanged()
    elseif event=='GUILDBANK_UPDATE_TABS' then self:stockTabsChanged(); self:updateUI()
    elseif event=='GUILDBANKLOG_UPDATE' then self:scanMoney()
    elseif event=='GUILDBANK_UPDATE_MONEY' then
        if self:active() and self.bankOpen then
            self:recordMoney(true)
            -- Check for a movement shortly; the balance alone proves no deposit.
            if not self.pending then self.nextBank=math.min(self.nextBank,clock()+2) end
            self:updateUI()
        end
    elseif event=='GUILD_EVENT_LOG_UPDATE' then self:scanEvents()
    elseif event=='GUILD_ROSTER_UPDATE' then
        if not self.db then self:init() end
        self:scanRoster()
    elseif event=='CHAT_MSG_ADDON' and self:active() then
        local prefix,msg,channel,sender=...
        if issecretvalue and (issecretvalue(prefix) or issecretvalue(msg) or issecretvalue(channel) or issecretvalue(sender)) then return end
        if prefix==S.PREFIX then self.sync:receive(msg,channel,sender) end
    end
end
local frame=CreateFrame('Frame'); A.frame=frame
for _,event in ipairs({'PLAYER_LOGIN','ADDON_LOADED','PLAYER_GUILD_UPDATE','GUILDBANKFRAME_OPENED','GUILDBANKFRAME_CLOSED',
    'PLAYER_INTERACTION_MANAGER_FRAME_SHOW','PLAYER_INTERACTION_MANAGER_FRAME_HIDE','GUILDBANKLOG_UPDATE','GUILDBANK_UPDATE_MONEY',
    'GUILDBANKBAGSLOTS_CHANGED','GUILDBANK_UPDATE_TABS',
    'GUILD_EVENT_LOG_UPDATE','GUILD_ROSTER_UPDATE','CHAT_MSG_ADDON'}) do
    -- An event unknown to this client must not stop the others from registering.
    pcall(frame.RegisterEvent,frame,event)
end
frame:SetScript('OnEvent',function(_,event,...) A:guard(event,A.onEvent,A,event,...) end)
local elapsed=0
frame:SetScript('OnUpdate',function(_,delta)
    elapsed=elapsed+delta; if elapsed<0.35 then return end; elapsed=0
    A:guard('OnUpdate',A.tick,A)
end)
SLASH_LILIBANQUE1='/lili'; SLASH_LILIBANQUE2='/lilibanque'
SlashCmdList.LILIBANQUE=function(text) A:guard('/lili',A.command,A,text) end
