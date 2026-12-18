"""Exporte un scénario fictif main → reroll avec le véritable addon et les API WoW simulées."""
import base64
import json
from pathlib import Path
from lupa.lua51 import LuaRuntime

root = Path(__file__).resolve().parents[1]
lua = LuaRuntime(unpack_returned_tuples=True)
lua.globals().ROOT = str(root)
# Réutilise les helpers du banc officiel, sans lancer ni modifier sa suite.
helpers, _ = (root / "tests/test.lua").read_text().split("\nfor _,t in ipairs(tests) do if not TEST_FILTER", 1)
first, control, after, after_peer = lua.execute(helpers + r'''
-- Fixed nonce so the server fixture is reproducible with any Lua 5.1 libc.
math.random=function() return 0xabcdef end
loadAddon()
local A=switchCharacter('Orin Fictif',1797000000)
scanDeposits({'Aube Fictive'})
NOW=NOW+18000
scanDeposits({'Cendre Fictive'})
assert(#A.db.gaps==1 and #SOUNDS==1 and chat('Attention :'))
local E=LiLiBanque.Export
local first=E.build(A.db)
NOW=NOW+60; fire('GUILD_ROSTER_UPDATE')
local control=E.build(A.db)
A=switchCharacter('Velka Fictive',NOW+60)
fire('GUILD_ROSTER_UPDATE') -- Aucune nouvelle visite à la banque.
assert(#A.db.gaps==1 and #SOUNDS==0 and count(A.db.ledger)==2)
local stage=LiLiBanque.Export.build(A.db)
-- Un pair vierge reçoit les deux lignes, sans inventer ni transmettre un trou local.
local peer=freshOfficer(A,false)
assert(count(peer.ledger)==2 and #peer.gaps==0)
local peerExport=LiLiBanque.Export.build(peer)
return first,control,stage,peerExport
''')

def payload(export):
    return json.loads(base64.b64decode(export.split('!')[2]))


def as_lua(value):
    if isinstance(value, dict):
        return '{' + ','.join('[' + as_lua(k) + ']=' + as_lua(v) for k, v in value.items()) + '}'
    if isinstance(value, list):
        return '{' + ','.join(as_lua(v) for v in value) + '}'
    if value is None:
        return 'nil'
    return json.dumps(value, ensure_ascii=False)


p1, p2, p3, peer = map(payload, (first, control, after, after_peer))
assert p1['gaps'] == p2['gaps'] == p3['gaps'] and len(p1['gaps']) == 1
assert p1['ledger'] == p2['ledger'] == p3['ledger']
assert p1['scannedBy'].keys() == p2['scannedBy'].keys() == {'Orin Fictif'}
assert p3['scannedBy'].keys() == {'Orin Fictif', 'Velka Fictive'}
print(json.dumps({
    'paste': first, 'control': 'LiLiBanqueDB = ' + as_lua(p2),
    'after': 'LiLiBanqueDB = ' + as_lua(p3), 'initialLua': 'LiLiBanqueDB = ' + as_lua(p1),
    'pc': p1, 'peer': peer,
}))
