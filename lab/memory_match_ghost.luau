--!nocheck
-- Test J: Ghost Memory Match on Night Memory Match (5M Honey, off cooldown).
-- Rerolls raw boards with Start + SelectTile scans without paying, stops on a
-- board containing a high-tier Night pool item, then fires ToyEvent to commit
-- the activation, matches every pair on the board (target first), and Finishes.
-- ALT ONLY: raw MemoryMatchEvent/ToyEvent traffic can be flagged.
-- online: any detection = account ban, use an alt.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local ToyEvent = EventsFolder:WaitForChild("ToyEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Night Memory Match"
local GAME_TYPE = "Night"
local MAX_REROLLS = 200

-- Match order (rarest/best first) for the Night pool tile names.
local PLAY_PRIORITY = {
	"StarTreat",
	"NightBell",
	"StarJelly",
	"Stinger",
	"Ticket5",
	"Honeysuckle",
	"Treat500",
	"FieldDice",
	"Micro-Converter",
	"MoonCharm",
	"MagicBean",
	"Glitter",
	"Oil",
	"Enzymes",
}

-- Reroll until at least one of these is on the board.
local TARGETS = {
	StarTreat = true,
	NightBell = true,
	StarJelly = true,
	Stinger = true,
	Ticket5 = true,
	Honeysuckle = true,
	Treat500 = true,
}

local function getActiveBoard()
	local ok, active = pcall(debug.getupvalue, Manager.SetActiveGame, 2)
	if not ok or type(active) ~= "table" then
		return nil
	end
	if active.Finished then
		return nil
	end
	return active
end

if getActiveBoard() then
	print("local Memory Match board open; aborting without touching it.")
	return
end

local typeInfo = GameTypes[GAME_TYPE]
if not typeInfo then
	print("missing GameType config", GAME_TYPE)
	return
end
local numTiles = typeInfo.NumRows * typeInfo.NumCols
local playCost = typeInfo.PlayCost or 0
local cooldown = typeInfo.Cooldown or 0

local function fire(action, payload)
	payload = payload or {}
	payload.Action = action
	MemoryMatchEvent:FireServer(payload)
end

local function waitFor(predicate, timeout)
	local deadline = os.clock() + timeout
	while not predicate() and os.clock() < deadline do
		task.wait(0.02)
	end
	return predicate()
end

local currentLabel = "reroll"
local revealed = {}
local revealCount = 0
local mmConnection = MemoryMatchEvent.OnClientEvent:Connect(function(packet)
	if type(packet) ~= "table" or packet.Action ~= "RevealTile" then
		return
	end
	if revealed[packet.TileIndex] == nil then
		revealCount += 1
	end
	revealed[packet.TileIndex] = packet.TileType
end)

local rewardPacks = {}
local packConnection = nil
local packEvent = EventsFolder:WaitForChild("ServerItemPackEvent", 5)
if packEvent then
	packConnection = packEvent.OnClientEvent:Connect(function(action, pack)
		if type(pack) ~= "table" then
			return
		end
		local category = pack.C or pack.Category
		if category == "Pollen" or category == "Honey" then
			return
		end
		local source = pack.S or pack.Source
		local packType = pack.T or pack.Type
		local amount = pack.A or pack.Amount
		table.insert(rewardPacks, {
			label = currentLabel,
			category = category,
			packType = packType,
			amount = amount,
			source = source,
		})
		print(("PACK[%s]: %s %s/%s x%s source=%s"):format(
			currentLabel,
			tostring(action),
			tostring(category),
			tostring(packType),
			tostring(amount),
			tostring(source)
		))
	end)
end

local watchAlerts = false
local claimAlerts = {}
local alertConnection = nil
local alertEvent = EventsFolder:WaitForChild("ReceiveAlert", 5)
if alertEvent then
	alertConnection = alertEvent.OnClientEvent:Connect(function(message)
		if watchAlerts then
			local text = tostring(message)
			table.insert(claimAlerts, text)
			print(("ALERT: %s"):format(text))
		end
	end)
end

local function getStats()
	local ok, stats = pcall(function()
		return require(ReplicatedStorage.ClientStatCache):Get()
	end)
	if not ok or type(stats) ~= "table" then
		return nil
	end
	return stats
end

local function snapshot()
	local stats = getStats()
	if not stats then
		return nil
	end
	local eggs = {}
	if type(stats.Eggs) == "table" then
		for key, value in pairs(stats.Eggs) do
			eggs[key] = value
		end
	end
	local toyTime = nil
	if type(stats.ToyTimes) == "table" then
		toyTime = stats.ToyTimes[MACHINE_NAME]
	end
	return {
		Honey = stats.Honey,
		Eggs = eggs,
		ToyTime = toyTime,
		packCount = #rewardPacks,
	}
end

local function printSnapshotDiff(label, before, after)
	if not before or not after then
		print(label, "snapshot unavailable")
		return false
	end
	local changed = false
	if before.Honey ~= after.Honey then
		print(("DIFF[%s] Honey: %s -> %s"):format(label, tostring(before.Honey), tostring(after.Honey)))
		changed = true
	end
	if before.ToyTime ~= after.ToyTime then
		print(("DIFF[%s] ToyTime: %s -> %s"):format(label, tostring(before.ToyTime), tostring(after.ToyTime)))
	end
	for key, value in pairs(after.Eggs) do
		local old = before.Eggs[key] or 0
		if old ~= value then
			print(("DIFF[%s] Egg %s: %s -> %s"):format(label, tostring(key), tostring(old), tostring(value)))
			changed = true
		end
	end
	for key, value in pairs(before.Eggs) do
		if after.Eggs[key] == nil then
			print(("DIFF[%s] Egg %s removed (was %s)"):format(label, tostring(key), tostring(value)))
			changed = true
		end
	end
	print(("[%s] new packs: %d"):format(label, (after.packCount or 0) - (before.packCount or 0)))
	return changed
end

local function cleanup()
	if packConnection then
		packConnection:Disconnect()
	end
	if alertConnection then
		alertConnection:Disconnect()
	end
	mmConnection:Disconnect()
end

local function buildGroups()
	local groups = {}
	for index = 1, numTiles do
		local tileType = revealed[index]
		if tileType then
			local group = groups[tileType]
			if not group then
				group = {}
				groups[tileType] = group
			end
			table.insert(group, index)
		end
	end
	return groups
end

local function boardText(groups)
	local parts = {}
	for _, name in ipairs(PLAY_PRIORITY) do
		local group = groups[name]
		if group then
			table.insert(parts, ("%sx%d"):format(name, #group))
		end
	end
	return table.concat(parts, ",")
end

local beforeState = snapshot()
local now = Workspace:GetServerTimeNow()
local last = beforeState and beforeState.ToyTime
if last and cooldown > 0 and now - last < cooldown then
	print(("Night on cooldown: remaining=%.0fs; aborting"):format(cooldown - (now - last)))
	cleanup()
	return
end
print(("ghost setup machine=%s type=%s cost=%s tiles=%d last=%s"):format(
	MACHINE_NAME,
	GAME_TYPE,
	tostring(playCost),
	numTiles,
	tostring(last)
))

local foundAttempt = nil
local foundGroups = nil
local foundTargets = nil

for attempt = 1, MAX_REROLLS do
	table.clear(revealed)
	revealCount = 0

	fire("Start", { GameType = GAME_TYPE })
	task.wait(0.35)

	for index = 1, numTiles do
		fire("SelectTile", { TileIndex = index })
		task.wait(0.06)
	end
	waitFor(function()
		return revealCount >= numTiles
	end, 1.5)

	local missing = 0
	for index = 1, numTiles do
		if revealed[index] == nil then
			missing += 1
		end
	end

	if revealCount == 0 then
		print(("reroll %d: no board responses; aborting"):format(attempt))
		break
	end

	local groups = buildGroups()
	local hits = {}
	for _, name in ipairs(PLAY_PRIORITY) do
		if TARGETS[name] and groups[name] and #groups[name] >= 2 then
			table.insert(hits, name)
		end
	end

	if #hits > 0 then
		foundAttempt = attempt
		foundGroups = groups
		foundTargets = hits
		print(("FOUND board#%d reveals=%d missing=%d targets=%s board=%s"):format(
			attempt,
			revealCount,
			missing,
			table.concat(hits, ","),
			boardText(groups)
		))
		break
	end

	if attempt == 1 or attempt % 20 == 0 then
		print(("reroll %d reveals=%d missing=%d no target board=%s"):format(
			attempt,
			revealCount,
			missing,
			boardText(groups)
		))
	end

	fire("RevealAll")
	task.wait(0.12)
	fire("Finish")
	task.wait(0.40)
end

if not foundAttempt then
	print(("no target board after %d rerolls; aborting without ToyEvent"):format(MAX_REROLLS))
	cleanup()
	return
end

local beforeToy = snapshot()
print(("firing ToyEvent(%s) for board#%d cost=%s"):format(
	MACHINE_NAME,
	foundAttempt,
	tostring(playCost)
))
ToyEvent:FireServer(MACHINE_NAME)
task.wait(1.0)
local afterToy = snapshot()
printSnapshotDiff("toyevent", beforeToy, afterToy)

local accepted = beforeToy ~= nil
	and afterToy ~= nil
	and (beforeToy.ToyTime ~= afterToy.ToyTime or beforeToy.Honey ~= afterToy.Honey)
if not accepted then
	print("ToyEvent not accepted; abandoning board without spending")
	fire("RevealAll")
	task.wait(0.12)
	fire("Finish")
	cleanup()
	return
end
print("ToyEvent accepted; matching board")

-- Scan paired consecutive tiles (1,2), (3,4), ...; track any pairs that
-- matched during the scan so we do not re-select already-matched tiles.
local scanMatched = {}
for k = 1, numTiles - 1, 2 do
	local a, b = revealed[k], revealed[k + 1]
	if a and a == b then
		scanMatched[k] = true
		scanMatched[k + 1] = true
		print(("SCAN_MATCH %s tiles %d,%d"):format(a, k, k + 1))
	end
end

local function unmatchedTiles(group)
	local out = {}
	for _, index in ipairs(group) do
		if not scanMatched[index] then
			table.insert(out, index)
		end
	end
	return out
end

local pairOrder = {}
local listed = {}
for _, name in ipairs(PLAY_PRIORITY) do
	local group = foundGroups[name]
	if group then
		listed[name] = true
		local tiles = unmatchedTiles(group)
		for k = 1, #tiles - 1, 2 do
			table.insert(pairOrder, { name, tiles[k], tiles[k + 1] })
		end
	end
end
for name, group in pairs(foundGroups) do
	if not listed[name] then
		local tiles = unmatchedTiles(group)
		for k = 1, #tiles - 1, 2 do
			table.insert(pairOrder, { name, tiles[k], tiles[k + 1] })
		end
	end
end

local sentPairs = 0
for _, pair in ipairs(pairOrder) do
	fire("SelectTile", { TileIndex = pair[2] })
	task.wait(0.12)
	fire("SelectTile", { TileIndex = pair[3] })
	task.wait(0.20)
	sentPairs += 1
	print(("MATCH %d %s tiles %d,%d"):format(sentPairs, pair[1], pair[2], pair[3]))
end
print(("pairs sent=%d reveals=%d"):format(sentPairs, revealCount))

currentLabel = "claim"
fire("RevealAll")
waitFor(function()
	return revealCount >= numTiles
end, 1.0)
task.wait(1.3)
watchAlerts = true
fire("Finish")
print("Finish sent; waiting for payout")
task.wait(3.5)
watchAlerts = false

local afterGame = snapshot()
printSnapshotDiff("claim", beforeToy, afterGame)
local claimPacks = 0
for _, pack in ipairs(rewardPacks) do
	if pack.label == "claim" then
		claimPacks += 1
	end
end
print(("result board#%d targets=%s pairs=%d reward=%s packs=%d alerts=%d"):format(
	foundAttempt,
	table.concat(foundTargets, ","),
	sentPairs,
	tostring(claimPacks > 0 or #claimAlerts > 0),
	claimPacks,
	#claimAlerts
))

cleanup()
print("probe done")
