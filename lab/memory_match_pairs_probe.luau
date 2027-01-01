--!nocheck
-- Test K: do unvalidated raw Memory Match pairs count toward Totals.MemoryMatchPairs
-- (Top Memory Matchers daily leaderboard)?
-- Zero-cost: raw Start/RevealAll/SelectTile/Finish on Basic with no ToyEvent.
-- Does not touch ToyTimes, Honey, or an open local board.
-- online: raw MemoryMatchEvent traffic can be flagged; use an alt.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)
local Events = require(EventsFolder)

local GAME_TYPE = "Basic"
local MACHINE_LABEL = "Memory Match"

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

local function readStats()
	local ok, stats = pcall(function()
		return Events.ClientCall("RetrievePlayerStats")
	end)
	if not ok or type(stats) ~= "table" then
		return nil
	end
	return stats
end

local function readBackup()
	local ok, backups = pcall(function()
		return Events.ClientCall("RetrievePlayerStatsIntervalBackups")
	end)
	if not ok or type(backups) ~= "table" then
		return nil
	end
	local day = backups.Day
	if type(day) ~= "table" then
		return nil
	end
	return day.Stats or day
end

local function readPairStats()
	local stats = readStats()
	local backup = readBackup()
	local total = nil
	local daily = nil
	if stats and type(stats.Totals) == "table" then
		total = stats.Totals.MemoryMatchPairs or 0
	end
	if stats and backup and type(backup.Totals) == "table" then
		local base = backup.Totals.MemoryMatchPairs or 0
		if total then
			daily = total - base
		end
	end
	return total, daily, stats
end

local function printPairStats(label)
	local total, daily, stats = readPairStats()
	local honey = stats and stats.Honey
	local toyTime = stats and type(stats.ToyTimes) == "table" and stats.ToyTimes[MACHINE_LABEL] or nil
	print(("%s pairsTotal=%s pairsDaily=%s honey=%s toyTime=%s"):format(
		label,
		tostring(total),
		tostring(daily),
		tostring(honey),
		tostring(toyTime)
	))
	return total, daily, honey, toyTime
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

local packs = 0
local packConnection = nil
local packEvent = EventsFolder:WaitForChild("ServerItemPackEvent", 5)
if packEvent then
	packConnection = packEvent.OnClientEvent:Connect(function(_, pack)
		if type(pack) ~= "table" then
			return
		end
		local category = pack.C or pack.Category
		if category == "Pollen" or category == "Honey" then
			return
		end
		packs += 1
		print(("PACK: %s %s/%s x%s source=%s"):format(
			tostring(_),
			tostring(category),
			tostring(pack.T or pack.Type),
			tostring(pack.A or pack.Amount),
			tostring(pack.S or pack.Source)
		))
	end)
end

local alerts = 0
local alertConnection = nil
local alertEvent = EventsFolder:WaitForChild("ReceiveAlert", 5)
if alertEvent then
	alertConnection = alertEvent.OnClientEvent:Connect(function(message)
		alerts += 1
		print(("ALERT: %s"):format(tostring(message)))
	end)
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

local baseTotal, baseDaily, baseHoney, baseToyTime = printPairStats("before")

-- Optional: time until daily reset (midnight CST).
local okTime, secondsLeft = pcall(function()
	return require(ReplicatedStorage.CentralTime).SecondsUntilNextDay()
end)
if okTime then
	print(("dailyResetIn=%ds"):format(math.floor(secondsLeft)))
end

print(("raw start type=%s tiles=%d"):format(GAME_TYPE, numTiles))
fire("Start", { GameType = GAME_TYPE })
task.wait(0.45)
fire("RevealAll")
waitFor(function()
	return revealCount >= numTiles
end, 2.0)

print(("revealed=%d/%d"):format(revealCount, numTiles))
if revealCount < numTiles then
	print("raw RevealAll did not expose full board; aborting")
	fire("Finish")
	task.wait(0.4)
	cleanup()
	return
end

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

local pairsList = {}
for tileType, group in pairs(groups) do
	for k = 1, #group - 1, 2 do
		table.insert(pairsList, { tileType, group[k], group[k + 1] })
	end
end
table.sort(pairsList, function(a, b)
	return a[2] < b[2]
end)
print(("matchingPairs=%d"):format(#pairsList))

local sentPairs = 0
for _, pair in ipairs(pairsList) do
	fire("SelectTile", { TileIndex = pair[2] })
	task.wait(0.12)
	fire("SelectTile", { TileIndex = pair[3] })
	task.wait(0.22)
	sentPairs += 1
	print(("SENT_PAIR %d %s tiles %d,%d"):format(sentPairs, pair[1], pair[2], pair[3]))
end

printPairStats("after_pairs")
fire("Finish")
task.wait(1.3)
local finalTotal, finalDaily, finalHoney, finalToyTime = printPairStats("after_finish")

local totalDelta = nil
if baseTotal and finalTotal then
	totalDelta = finalTotal - baseTotal
end
local dailyDelta = nil
if baseDaily and finalDaily then
	dailyDelta = finalDaily - baseDaily
end
print(("RESULT sentPairs=%d packs=%d alerts=%d totalDelta=%s dailyDelta=%s honeyChanged=%s toyTimeChanged=%s"):format(
	sentPairs,
	packs,
	alerts,
	tostring(totalDelta),
	tostring(dailyDelta),
	tostring(baseHoney ~= finalHoney),
	tostring(baseToyTime ~= finalToyTime)
))

cleanup()
print("probe done")
