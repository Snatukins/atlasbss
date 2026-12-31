--!nocheck
-- Hardened headless Memory Match bypass for the Basic "Memory Match" machine.
--
-- Flow (all through ReplicatedStorage.Events.MemoryMatchEvent):
--   1. clear any stale raw board
--   2. raw Start (no ToyEvent, no machine cooldown, no GUI)
--   3. RevealAll to read the hidden board
--   4. SelectTile known pairs, rarest first
--   5. RevealAll + Finish to settle the raw server board
--
-- No GUI, no character movement, no local timer edits, no ToyEvent.
-- Aborts without firing if a local/Atlas Memory Match board is already open.
-- ALT ONLY: raw MemoryMatchEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local MemoryMatchEvent = ReplicatedStorage.Events:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Memory Match"
local START_SETTLE = 0.75
local REVEAL_WAIT = 2.5
local SELECT_WAIT = 1.0
local SELECT_DELAY = 0.12
local PAIR_DELAY = 0.2
local CLEANUP_DELAY = 0.3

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

local function getMachineInfo(name)
	local toys = workspace:FindFirstChild("Toys")
	local model = toys and toys:FindFirstChild(name)
	if not model then
		return nil, nil
	end

	local gameType = model:FindFirstChild("GameType")
	local cooldown = model:FindFirstChild("Cooldown")
	return gameType and gameType.Value or nil, cooldown and cooldown.Value or nil
end

local function fire(action, payload)
	payload = payload or {}
	payload.Action = action
	MemoryMatchEvent:FireServer(payload)
end

if getActiveBoard() then
	print("Memory Match board already open locally; aborting without touching it.")
	return
end

local gameType, cooldown = getMachineInfo(MACHINE_NAME)
gameType = gameType or "Basic"

local typeInfo = GameTypes[gameType]
if not typeInfo then
	warn("unknown Memory Match GameType: " .. tostring(gameType))
	return
end
local numTiles = typeInfo.NumRows * typeInfo.NumCols

local cacheOk, cache = pcall(function()
	return require(ReplicatedStorage.ClientStatCache):Get()
end)
local toyTimes = cacheOk and type(cache) == "table" and cache.ToyTimes or nil
local lastUsed = toyTimes and toyTimes[MACHINE_NAME] or nil
local remaining = nil
if cooldown and lastUsed then
	remaining = math.max(0, cooldown - (workspace:GetServerTimeNow() - lastUsed))
end

print(
	("bypassing %s (%s): local cooldown left=%s, tiles=%d"):format(
		MACHINE_NAME,
		tostring(gameType),
		remaining and ("%ds"):format(math.floor(remaining)) or "unknown",
		numTiles
	)
)

-- Clear any stale raw board from a previous run before attaching the listener.
fire("RevealAll")
task.wait(CLEANUP_DELAY)
fire("Finish")
task.wait(CLEANUP_DELAY)

local seen = {}
local seenCount = 0
local revealPackets = 0

local function onPacket(packet)
	if type(packet) ~= "table" then
		return
	end

	if packet.Action == "RevealTile" then
		revealPackets += 1
		if seen[packet.TileIndex] == nil then
			seenCount += 1
		end
		seen[packet.TileIndex] = packet.TileType
		print(("RevealTile %s -> %s"):format(tostring(packet.TileIndex), tostring(packet.TileType)))
	else
		print("event", tostring(packet.Action))
	end
end

local function waitUntil(predicate, timeout)
	local deadline = os.clock() + timeout
	while not predicate() and os.clock() < deadline do
		task.wait(0.05)
	end
	return predicate()
end

local connection = MemoryMatchEvent.OnClientEvent:Connect(onPacket)

local function cleanupAndDisconnect()
	if connection then
		connection:Disconnect()
		connection = nil
	end
	fire("RevealAll")
	task.wait(CLEANUP_DELAY)
	fire("Finish")
	task.wait(CLEANUP_DELAY)
end

-- Raw Start: no ToyEvent, no machine cooldown check, no Honey deduction expected.
fire("Start", { GameType = gameType })
task.wait(START_SETTLE)

-- Try a direct RevealAll first; fall back to the proven SelectTile(1) -> RevealAll path.
fire("RevealAll")
waitUntil(function()
	return seenCount >= numTiles
end, REVEAL_WAIT)

local pendingIndex = nil
if seenCount < numTiles then
	print(("direct RevealAll returned %d/%d; retrying through SelectTile(1)"):format(seenCount, numTiles))

	local mark = revealPackets
	fire("SelectTile", { TileIndex = 1 })
	if not waitUntil(function()
		return revealPackets > mark
	end, 1.5) then
		print("server rejected raw Start/SelectTile; no bypass")
		cleanupAndDisconnect()
		return
	end

	pendingIndex = 1
	fire("RevealAll")
	waitUntil(function()
		return seenCount >= numTiles
	end, REVEAL_WAIT)
end

if seenCount < numTiles then
	print(("incomplete board after RevealAll (%d/%d); aborting"):format(seenCount, numTiles))
	cleanupAndDisconnect()
	return
end

print(("full board: %d/%d tiles"):format(seenCount, numTiles))

-- Group tiles into pairs.
local firstByType = {}
local pairs = {}
for index = 1, numTiles do
	local tileType = seen[index]
	if tileType then
		local first = firstByType[tileType]
		if first then
			table.insert(pairs, { first, index, tileType })
			firstByType[tileType] = nil
		else
			firstByType[tileType] = index
		end
	end
end

if #pairs * 2 ~= numTiles then
	print(("could not pair full board (%d pairs for %d tiles); aborting"):format(#pairs, numTiles))
	cleanupAndDisconnect()
	return
end

-- Prefer rarer prizes first because the server caps the number of selections.
local function chanceFor(tileType)
	local entry = typeInfo.PoolByName and typeInfo.PoolByName[tileType]
	return entry and (entry.Chance or 1) or 1
end

table.sort(pairs, function(a, b)
	local chanceA = chanceFor(a[3])
	local chanceB = chanceFor(b[3])
	if chanceA == chanceB then
		return a[1] < b[1]
	end
	return chanceA < chanceB
end)

-- If tile 1 is still the pending first pick, its pair must be completed first.
if pendingIndex then
	for i, pair in ipairs(pairs) do
		if pair[1] == pendingIndex or pair[2] == pendingIndex then
			if i > 1 then
				table.remove(pairs, i)
				table.insert(pairs, 1, pair)
			end
			break
		end
	end
end

local pairParts = {}
for i, pair in ipairs(pairs) do
	pairParts[i] = ("(%d,%d)=%s"):format(pair[1], pair[2], pair[3])
end
print("pairs:", table.concat(pairParts, " "))

local function selectTile(index)
	local before = revealPackets
	fire("SelectTile", { TileIndex = index })
	local accepted = waitUntil(function()
		return revealPackets > before
	end, SELECT_WAIT)
	task.wait(SELECT_DELAY)
	return accepted
end

local acceptedSelects = 0
local completedPairs = 0
local stoppedEarly = false

for _, pair in ipairs(pairs) do
	for _, index in ipairs({ pair[1], pair[2] }) do
		if index ~= pendingIndex then
			if not selectTile(index) then
				stoppedEarly = true
				break
			end
			acceptedSelects += 1
		end
	end

	if stoppedEarly then
		break
	end

	pendingIndex = nil
	completedPairs += 1
	task.wait(PAIR_DELAY)
end

print(
	("pairs completed: %d/%d, accepted SelectTile calls: %d%s"):format(
		completedPairs,
		#pairs,
		acceptedSelects,
		stoppedEarly and " (server stopped responding early)" or ""
	)
)

cleanupAndDisconnect()
print("raw board finished; check chat, Honey, and items for rewards")
