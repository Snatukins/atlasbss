--!nocheck
-- Test G2: pick an off-cooldown Memory Match machine, validate it with
-- ToyEvent, then play the raw board and force at least one matched pair.
-- ALT ONLY: raw ToyEvent/MemoryMatchEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local ToyEvent = EventsFolder:WaitForChild("ToyEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAMES = {
	"Memory Match",
	"Mega Memory Match",
	"Night Memory Match",
	"Extreme Memory Match",
	"Winter Memory Match",
}
local FALLBACK_GAME_TYPES = {
	["Memory Match"] = "Basic",
	["Mega Memory Match"] = "BadgeGuild",
	["Night Memory Match"] = "Night",
	["Extreme Memory Match"] = "35Zone",
	["Winter Memory Match"] = "Winter",
}
local MAX_PAIRS = 10

local machineName = nil
local gameType = nil
local typeInfo = nil
local numTiles = 0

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
			action = action,
			category = category,
			packType = packType,
			amount = amount,
			source = source,
		})
		print(("REWARD PACK: %s %s/%s x%s source=%s"):format(
			tostring(action),
			tostring(category),
			tostring(packType),
			tostring(amount),
			tostring(source)
		))
	end)
end

local watchAlerts = false
local finishAlerts = {}
local alertConnection = nil
local alertEvent = EventsFolder:WaitForChild("ReceiveAlert", 5)
if alertEvent then
	alertConnection = alertEvent.OnClientEvent:Connect(function(message)
		if watchAlerts then
			local text = tostring(message)
			table.insert(finishAlerts, text)
			print(("ALERT_FINISH: %s"):format(text))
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

local function statsSnapshot()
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
	if type(stats.ToyTimes) == "table" and machineName then
		toyTime = stats.ToyTimes[machineName]
	end
	return {
		Honey = stats.Honey,
		Eggs = eggs,
		ToyTime = toyTime,
		packCount = #rewardPacks,
	}
end

local function printEggDiff(label, before, after)
	if not before or not after then
		print(label, "stat snapshot unavailable")
		return false
	end
	local changed = false
	for key, value in pairs(after.Eggs) do
		local old = before.Eggs[key] or 0
		if old ~= value then
			print(("REWARD %s Egg %s: %s -> %s"):format(label, tostring(key), tostring(old), tostring(value)))
			changed = true
		end
	end
	for key, value in pairs(before.Eggs) do
		if after.Eggs[key] == nil then
			print(("REWARD %s Egg %s removed (was %s)"):format(label, tostring(key), tostring(value)))
			changed = true
		end
	end
	local newPacks = (after.packCount or 0) - (before.packCount or 0)
	if newPacks > 0 then
		changed = true
	end
	print(("%s new prize packs: %d"):format(label, newPacks))
	return changed
end

-- Pick an unlocked, previously used, off-cooldown machine, cheapest first.
local stats = getStats()
local toyTimes = if stats and type(stats.ToyTimes) == "table" then stats.ToyTimes else {}
local now = Workspace:GetServerTimeNow()
local toysFolder = Workspace:FindFirstChild("Toys")
local best = nil
for _, name in ipairs(MACHINE_NAMES) do
	local toy = toysFolder and toysFolder:FindFirstChild(name)
	if toy then
		local gtInst = toy:FindFirstChild("GameType")
		local gt = if gtInst then tostring(gtInst.Value) else FALLBACK_GAME_TYPES[name]
		local info = gt and GameTypes[gt]
		if info then
			local last = toyTimes[name]
			local cooldown = info.Cooldown
			local cdInst = toy:FindFirstChild("Cooldown")
			if cdInst and cdInst:IsA("NumberValue") then
				cooldown = cdInst.Value
			end
			local elapsed = if last then now - last else math.huge
			local remaining = if last then math.max(0, cooldown - elapsed) else 0
			local busy = false
			local busyInst = toy:FindFirstChild("Busy")
			if busyInst and busyInst:IsA("BoolValue") then
				busy = busyInst.Value
			end
			print(("candidate %s type=%s cost=%s last=%s cd=%s remaining=%.0fs busy=%s"):format(
				name,
				tostring(gt),
				tostring(info.PlayCost),
				tostring(last),
				tostring(cooldown),
				remaining,
				tostring(busy)
			))
			if not busy and last ~= nil and remaining <= 1 then
				local cost = info.PlayCost or 0
				if not best or cost < best.cost then
					best = { name = name, gameType = gt, info = info, cost = cost }
				end
			end
		end
	end
end

if not best then
	print("no off-cooldown Memory Match machine with prior usage; aborting.")
	if packConnection then
		packConnection:Disconnect()
	end
	if alertConnection then
		alertConnection:Disconnect()
	end
	mmConnection:Disconnect()
	return
end

machineName = best.name
gameType = best.gameType
typeInfo = GameTypes[gameType]
numTiles = typeInfo.NumRows * typeInfo.NumCols
print(("selected %s type=%s cost=%s tiles=%d chances=%d"):format(
	machineName,
	gameType,
	tostring(best.cost),
	numTiles,
	typeInfo.Chances
))

local beforeToy = statsSnapshot()
if beforeToy and beforeToy.ToyTime then
	local remaining = math.max(0, typeInfo.Cooldown - (now - beforeToy.ToyTime))
	print(("remaining_before=%.0fs ToyTime=%s"):format(remaining, tostring(beforeToy.ToyTime)))
end

print("firing raw ToyEvent for", machineName)
ToyEvent:FireServer(machineName)
task.wait(1.0)

local afterToy = statsSnapshot()
if afterToy and beforeToy then
	print(("after ToyEvent Honey: %s -> %s, ToyTime: %s -> %s"):format(
		tostring(beforeToy.Honey),
		tostring(afterToy.Honey),
		tostring(beforeToy.ToyTime),
		tostring(afterToy.ToyTime)
	))
end

if not afterToy or not beforeToy or not afterToy.ToyTime or not beforeToy.ToyTime or afterToy.ToyTime <= beforeToy.ToyTime then
	print("ToyEvent was not accepted; aborting without starting a board.")
	if packConnection then
		packConnection:Disconnect()
	end
	if alertConnection then
		alertConnection:Disconnect()
	end
	mmConnection:Disconnect()
	return
end

local beforeGame = statsSnapshot()
print("ToyEvent accepted; starting board")

fire("Start", { GameType = gameType })
task.wait(0.75)

local matched = {}
local matchedCount = 0
local matchedTypes = {}
local failed = false

local function firstHidden()
	for index = 1, numTiles do
		if revealed[index] == nil then
			return index
		end
	end
	return nil
end

local function findKnownPair()
	local seen = {}
	for index = 1, numTiles do
		local tileType = revealed[index]
		if tileType and not matched[index] then
			local other = seen[tileType]
			if other then
				return other, index
			end
			seen[tileType] = index
		end
	end
	return nil
end

local function findKnownMatch(tileType, exclude)
	for index = 1, numTiles do
		if index ~= exclude and not matched[index] and revealed[index] == tileType then
			return index
		end
	end
	return nil
end

for pairIndex = 1, MAX_PAIRS do
	if matchedCount > 0 and pairIndex > typeInfo.Chances then
		break
	end

	local firstIndex = nil
	local secondIndex = nil
	local firstType = nil
	local secondType = nil
	local secondKnown = false

	local knownA, knownB = findKnownPair()
	if knownA then
		firstIndex = knownA
		secondIndex = knownB
		firstType = revealed[knownA]
		secondType = revealed[knownB]
		secondKnown = true
		fire("SelectTile", { TileIndex = firstIndex })
		task.wait(0.12)
		fire("SelectTile", { TileIndex = secondIndex })
		task.wait(0.12)
	else
		firstIndex = firstHidden()
		if not firstIndex then
			break
		end
		fire("SelectTile", { TileIndex = firstIndex })
		if not waitFor(function()
			return revealed[firstIndex] ~= nil
		end, 1.5) then
			print(("pair %d first pick %d got no tile"):format(pairIndex, firstIndex))
			failed = true
			break
		end
		task.wait(0.10)
		firstType = revealed[firstIndex]

		secondIndex = findKnownMatch(firstType, firstIndex)
		if secondIndex then
			secondKnown = true
			secondType = revealed[secondIndex]
			fire("SelectTile", { TileIndex = secondIndex })
			task.wait(0.15)
		else
			secondIndex = firstHidden()
			if not secondIndex then
				break
			end
			fire("SelectTile", { TileIndex = secondIndex })
			if not waitFor(function()
				return revealed[secondIndex] ~= nil
			end, 1.5) then
				print(("pair %d second pick %d got no tile"):format(pairIndex, secondIndex))
				failed = true
				break
			end
			task.wait(0.10)
			secondType = revealed[secondIndex]
		end
	end

	local isMatch = firstType ~= nil and firstType == secondType
	if isMatch and not matched[firstIndex] and not matched[secondIndex] then
		matched[firstIndex] = true
		matched[secondIndex] = true
		matchedCount += 1
		matchedTypes[firstType] = (matchedTypes[firstType] or 0) + 1
	end
	print(("P%d (%d,%d)=%s/%s %s total=%d"):format(
		pairIndex,
		firstIndex,
		secondIndex,
		tostring(firstType),
		tostring(secondType),
		isMatch and "MATCH" or "miss",
		matchedCount
	))

	task.wait(isMatch and 0.85 or 0.60)
end

local typesParts = {}
for tileType, count in pairs(matchedTypes) do
	table.insert(typesParts, ("%sx%d"):format(tostring(tileType), count))
end
print(("pairs done matched=%d reveals=%d types=%s"):format(
	matchedCount,
	revealCount,
	table.concat(typesParts, ",")
))

watchAlerts = true
fire("RevealAll")
waitFor(function()
	return revealCount >= numTiles
end, 2.0)
print(("RevealAll done reveals=%d"):format(revealCount))
task.wait(1.3)
fire("Finish")
print("Finish sent; waiting for payout")
task.wait(3.5)

local afterGame = statsSnapshot()
local gotReward = printEggDiff("GAME", beforeGame, afterGame)
print(("result matched=%d reward=%s packs=%d finishAlerts=%d failed=%s"):format(
	matchedCount,
	tostring(gotReward),
	#rewardPacks,
	#finishAlerts,
	tostring(failed)
))

if packConnection then
	packConnection:Disconnect()
end
if alertConnection then
	alertConnection:Disconnect()
end
mmConnection:Disconnect()
