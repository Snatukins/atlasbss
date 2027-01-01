--!nocheck
-- Test F: does the server accept SelectTile after the client's 3-chance cap?
-- Raw Start only; no ToyEvent, no GUI, cooldown untouched.
-- ALT ONLY: raw MemoryMatchEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Memory Match"
local GAME_TYPE = "Basic"
local typeInfo = GameTypes[GAME_TYPE]
local numTiles = typeInfo.NumRows * typeInfo.NumCols
local MAX_PICKS = math.min(numTiles, 10)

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
local mmConnection = MemoryMatchEvent.OnClientEvent:Connect(function(packet)
	if type(packet) ~= "table" or packet.Action ~= "RevealTile" then
		return
	end
	revealed[packet.TileIndex] = packet.TileType
end)

local ok, stats = pcall(function()
	return require(ReplicatedStorage.ClientStatCache):Get()
end)
if ok and type(stats) == "table" and type(stats.ToyTimes) == "table" then
	local parts = {}
	for key, value in pairs(stats.ToyTimes) do
		if tostring(key):find("Memory") then
			table.insert(parts, ("%s=%s"):format(tostring(key), tostring(value)))
		end
	end
	print("ToyTimes:", table.concat(parts, ", "))
end

fire("Start", { GameType = GAME_TYPE })
task.wait(0.75)

local got = 0
local picks = {}
for pick = 1, MAX_PICKS do
	fire("SelectTile", { TileIndex = pick })
	local answered = waitFor(function()
		return revealed[pick] ~= nil
	end, 0.9)
	if answered then
		got += 1
	end
	picks[pick] = revealed[pick]
	print(("pick %d %s=%s"):format(pick, answered and "OK" or "NO", tostring(picks[pick])))
	task.wait(0.18)
end

local pairsParts = {}
for i = 1, MAX_PICKS - 1, 2 do
	local a, b = picks[i], picks[i + 1]
	pairsParts[#pairsParts + 1] = ("(%d,%d)=%s/%s%s"):format(
		i,
		i + 1,
		tostring(a),
		tostring(b),
		(a ~= nil and a == b) and "*" or ""
	)
end
print(("answered=%d/%d pairs: %s"):format(got, MAX_PICKS, table.concat(pairsParts, " ")))

fire("RevealAll")
waitFor(function()
	local count = 0
	for _ in pairs(revealed) do
		count += 1
	end
	return count >= numTiles
end, 2.0)
local boardParts = {}
for index = 1, numTiles do
	boardParts[index] = ("%d=%s"):format(index, tostring(revealed[index]))
end
print("board:", table.concat(boardParts, ","))

fire("Finish")
task.wait(2.0)
print("cap test done; revealed", got, "picks before Finish")

mmConnection:Disconnect()
