--!nocheck
-- Auto Memory Match exploit.
-- Claims each unlocked Memory Match machine with a raw ToyEvent at its
-- cooldown reset, then starts the raw board, plays it with a perfect-memory
-- solver, and sends RevealAll + Finish for payout.
-- One board at a time, staggered by each machine's cooldown.
-- Does not move the character, touch AtlasBSS config/tasks, or touch a local
-- Memory Match GUI board. External remote traffic only.
-- Validated payout so far: one matched pair per validated Finish (Test G2).
-- Multi-pair payout and Night server time gate are unverified server-side.
-- ALT ONLY: raw ToyEvent/MemoryMatchEvent traffic can be flagged.
-- online: any detection = account ban, use an alt.

local CONFIG = {
	-- Attempt machines with no entry in ToyTimes (never used, possibly locked).
	PLAY_UNUSED = false,
	-- Night Memory Match only while Lighting.ClockTime is in the night window
	-- (same check Atlas uses: < 19 and > 5 is day).
	NIGHT_ONLY = true,
	-- Idle poll interval in seconds.
	POLL = 0.25,
	-- How long to wait for server acceptance of ToyEvent.
	TOY_ACCEPT_TIMEOUT = 4.0,
	-- Backoff after a rejected ToyEvent (doubles, capped).
	BACKOFF_BASE = 30,
	BACKOFF_MAX = 1800,
	-- Wait after firing Start before selecting tiles.
	START_SETTLE = 0.75,
	-- Timeout waiting for a RevealTile response to a new tile selection.
	REVEAL_TIMEOUT = 1.5,
	-- Post-pair settle (matches client animation delays: 0.85 / 0.60).
	MATCH_SETTLE = 0.85,
	MISS_SETTLE = 0.60,
	-- RevealAll / Finish timings.
	REVEAL_ALL_TIMEOUT = 2.5,
	FINISH_SETTLE = 1.3,
	FINISH_TIMEOUT = 3.5,
}

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local LocalPlayer = Players.LocalPlayer

local EventsFolder = ReplicatedStorage:WaitForChild("Events")
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local ToyEvent = EventsFolder:WaitForChild("ToyEvent")
local MemoryMatchManager = require(ReplicatedStorage:WaitForChild("MemoryMatchManager"))
local GameTypes = require(ReplicatedStorage:WaitForChild("MemoryMatchGameTypes"))
local ClientStatCache = require(ReplicatedStorage:WaitForChild("ClientStatCache"))

local FALLBACK_GAME_TYPES = {
	["Memory Match"] = "Basic",
	["Mega Memory Match"] = "BadgeGuild",
	["Night Memory Match"] = "Night",
	["Extreme Memory Match"] = "35Zone",
	["Winter Memory Match"] = "Winter",
}

local MACHINES = {
	{ name = "Memory Match", fallbackGameType = "Basic" },
	{ name = "Mega Memory Match", fallbackGameType = "BadgeGuild" },
	{ name = "Night Memory Match", fallbackGameType = "Night" },
	{ name = "Extreme Memory Match", fallbackGameType = "35Zone" },
	{ name = "Winter Memory Match", fallbackGameType = "Winter" },
}

local function log(fmt, ...)
	if select("#", ...) > 0 then
		print("[MM-AUTO] " .. string.format(fmt, ...))
	else
		print("[MM-AUTO] " .. tostring(fmt))
	end
end

local function fmtTime(seconds)
	seconds = math.max(0, math.floor((tonumber(seconds) or 0) + 0.5))
	local h = math.floor(seconds / 3600)
	local m = math.floor((seconds % 3600) / 60)
	local s = seconds % 60
	if h > 0 then
		return string.format("%dh%02dm", h, m)
	elseif m > 0 then
		return string.format("%dm%02ds", m, s)
	end
	return string.format("%ds", s)
end

-- Board / listener state.
local playing = false
local watchingFinish = false
local revealed = {}
local revealCount = 0
local boardRewards = {}
local boardAlerts = {}

local function getStats()
	local ok, stats = pcall(function()
		return ClientStatCache:Get()
	end)
	if ok and type(stats) == "table" then
		return stats
	end
	return nil
end

local function getActiveBoard()
	local ok, active = pcall(debug.getupvalue, MemoryMatchManager.SetActiveGame, 2)
	if not ok or type(active) ~= "table" then
		return nil
	end
	if active.Finished then
		return nil
	end
	return active
end

local function guiBoardBusy()
	if getActiveBoard() then
		return true
	end

	local playerGui = LocalPlayer and LocalPlayer:FindFirstChild("PlayerGui")
	local screenGui = playerGui and playerGui:FindFirstChild("ScreenGui")
	local layer = screenGui and screenGui:FindFirstChild("MinigameLayer")
	if layer and layer.Visible then
		for _, child in ipairs(layer:GetChildren()) do
			if child:IsA("ImageLabel") then
				local grid = child:FindFirstChild("GuiGrid")
				local chances = child:FindFirstChild("ChancesFrame")
				if grid and chances and child.Position.Y.Scale ~= 1 then
					return true
				end
			end
		end
	end
	return false
end

local function countItem(stats, item)
	local need = tonumber(item.Amount) or 0
	local have = 0
	local itemType = item.Type
	local category = item.Category

	if itemType then
		if type(stats.Eggs) == "table" and stats.Eggs[itemType] ~= nil then
			have = tonumber(stats.Eggs[itemType]) or 0
		elseif category and type(stats[category]) == "table" and stats[category][itemType] ~= nil then
			have = tonumber(stats[category][itemType]) or 0
		end
	elseif category == "Honey" or category == nil then
		have = tonumber(stats.Honey) or 0
	elseif type(stats[category]) == "number" then
		have = stats[category]
	else
		-- Fallback: every regular Memory Match machine charges Honey.
		have = tonumber(stats.Honey) or 0
	end

	return have >= need, need, have
end

local function questCompleted(stats, questName)
	local quests = stats and stats.Quests
	if type(quests) ~= "table" then
		return false
	end
	local completed = quests.Completed
	if type(completed) ~= "table" then
		return false
	end

	for _, entry in ipairs(completed) do
		if entry == questName then
			return true
		end
		if type(entry) == "table" then
			if entry.Name == questName or entry.Quest == questName or entry.Id == questName or entry[1] == questName then
				return true
			end
		end
	end
	if completed[questName] == true then
		return true
	end
	return false
end

local function requirementsOk(machine, stats)
	if type(stats) ~= "table" then
		return false, "stats unavailable"
	end

	local reqs = machine.reqs
	if type(reqs) == "table" then
		for _, req in ipairs(reqs) do
			local rtype = req.Type
			if rtype == "Have Items" and type(req.Items) == "table" then
				for _, item in ipairs(req.Items) do
					local ok, need, have = countItem(stats, item)
					if not ok then
						-- Keep the reason string stable (no live "have" value) so
						-- the daemon logs the wait once instead of every poll.
						return false, string.format(
							"need %s %s",
							tostring(need),
							tostring(item.Type or item.Category or "item")
						), string.format("have %s", tostring(have))
					end
				end
			elseif rtype == "Completed Quests" and type(req.Quests) == "table" then
				for _, questName in ipairs(req.Quests) do
					if not questCompleted(stats, questName) then
						return false, "quest not completed: " .. tostring(questName)
					end
				end
			else
				return false, "unsupported requirement: " .. tostring(rtype)
			end
		end
		local playCost = tonumber(machine.info.PlayCost) or 0
		if playCost > 0 and (tonumber(stats.Honey) or 0) < playCost then
			return false, "not enough Honey"
		end
		return true
	end

	-- Fallback if the Requirements module could not be read.
	if machine.name == "Winter Memory Match" then
		local snow = stats.Eggs and tonumber(stats.Eggs.Snowflake) or 0
		if snow < 100 then
			return false, "need 100 Snowflakes"
		end
		if not questCompleted(stats, "SpiritBearXmas26") then
			return false, "quest not completed: SpiritBearXmas26"
		end
		return true
	end
	local playCost = tonumber(machine.info.PlayCost) or 0
	if playCost > 0 and (tonumber(stats.Honey) or 0) < playCost then
		return false, "not enough Honey"
	end
	return true
end

local function hasBadge(stats, badgeSet, tier)
	local badges = stats and stats.Badges
	if type(badges) ~= "table" then
		return false
	end
	return (tonumber(badges[badgeSet]) or 0) >= (tonumber(tier) or 0)
end

local function effectiveTurns(typeInfo, stats)
	local base = tonumber(typeInfo.BaseChances or typeInfo.Chances) or 3
	local bonus = 0
	if type(typeInfo.BonusChanceBadges) == "table" then
		for _, pair in ipairs(typeInfo.BonusChanceBadges) do
			if type(pair) == "table" and hasBadge(stats, pair[1], pair[2]) then
				bonus += 1
			end
		end
	end
	return base + bonus
end

local function setupMachines()
	local toysFolder = Workspace:FindFirstChild("Toys")
	for _, machine in ipairs(MACHINES) do
		local toy = toysFolder and toysFolder:FindFirstChild(machine.name)
		machine.toy = toy
		if toy then
			local gtInst = toy:FindFirstChild("GameType")
			if gtInst then
				machine.gameType = tostring(gtInst.Value)
			else
				machine.gameType = machine.fallbackGameType or FALLBACK_GAME_TYPES[machine.name]
			end
			local info = GameTypes[machine.gameType]
			machine.info = info
			if info then
				machine.numTiles = (tonumber(info.NumRows) or 4) * (tonumber(info.NumCols) or 4)
				machine.cooldown = tonumber(info.Cooldown) or 0
				machine.playCost = tonumber(info.PlayCost) or 0
				local cdInst = toy:FindFirstChild("Cooldown")
				if cdInst and cdInst:IsA("NumberValue") then
					machine.cooldown = tonumber(cdInst.Value) or machine.cooldown
				end
			end

			local reqModule = toy:FindFirstChild("Requirements")
			if reqModule and reqModule:IsA("ModuleScript") then
				local ok, reqs = pcall(require, reqModule)
				if ok and type(reqs) == "table" then
					machine.reqs = reqs
				end
			end
		end
	end
end

local function fire(action, payload)
	payload = payload or {}
	payload.Action = action
	MemoryMatchEvent:FireServer(payload)
end

local function waitFor(predicate, timeout)
	local deadline = os.clock() + timeout
	while true do
		if predicate() then
			return true
		end
		if os.clock() >= deadline then
			return false
		end
		task.wait(0.02)
	end
end

-- Memory-perfect solver helpers.
local function findKnownPair(numTiles, matched)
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

local function findRevealedMatch(numTiles, matched, tileType, exclude)
	for index = 1, numTiles do
		if index ~= exclude and not matched[index] and revealed[index] == tileType then
			return index
		end
	end
	return nil
end

local function firstUnrevealed(numTiles, matched)
	for index = 1, numTiles do
		if not matched[index] and revealed[index] == nil then
			return index
		end
	end
	return nil
end

local function solveBoard(machine, maxTurns)
	local numTiles = machine.numTiles
	local matched = {}
	local matchedCount = 0
	local matchedTypes = {}
	local turns = 0
	local outcome = "ok"

	for turn = 1, maxTurns do
		if guiBoardBusy() then
			outcome = "gui"
			break
		end

		local firstIndex, secondIndex
		local pairA, pairB = findKnownPair(numTiles, matched)
		local firstWasHidden = false

		if pairA then
			firstIndex, secondIndex = pairA, pairB
		else
			firstIndex = firstUnrevealed(numTiles, matched)
			if not firstIndex then
				break
			end
			firstWasHidden = true
		end

		turns += 1

		fire("SelectTile", { TileIndex = firstIndex })
		if firstWasHidden then
			if not waitFor(function()
				return revealed[firstIndex] ~= nil
			end, CONFIG.REVEAL_TIMEOUT) then
				outcome = "stalled"
				break
			end
			task.wait(0.10)
		else
			task.wait(0.12)
		end

		local firstType = revealed[firstIndex]
		local secondWasHidden = false

		if not secondIndex then
			secondIndex = findRevealedMatch(numTiles, matched, firstType, firstIndex)
			if secondIndex then
				secondWasHidden = false
			else
				secondIndex = firstUnrevealed(numTiles, matched)
				if not secondIndex then
					break
				end
				secondWasHidden = true
			end
		else
			secondWasHidden = false
		end

		if guiBoardBusy() then
			outcome = "gui"
			break
		end

		fire("SelectTile", { TileIndex = secondIndex })
		if secondWasHidden then
			if not waitFor(function()
				return revealed[secondIndex] ~= nil
			end, CONFIG.REVEAL_TIMEOUT) then
				outcome = "stalled"
				break
			end
			task.wait(0.10)
		else
			task.wait(0.12)
		end

		local secondType = revealed[secondIndex]
		local isMatch = firstType ~= nil and firstType == secondType and not matched[firstIndex] and not matched[secondIndex]
		if isMatch then
			matched[firstIndex] = true
			matched[secondIndex] = true
			matchedCount += 1
			matchedTypes[firstType] = (matchedTypes[firstType] or 0) + 1
		end

		log(
			"%s T%d (%d,%d)=%s/%s %s total=%d",
			machine.name,
			turns,
			firstIndex,
			secondIndex,
			tostring(firstType),
			tostring(secondType),
			isMatch and "MATCH" or "miss",
			matchedCount
		)

		task.wait(isMatch and CONFIG.MATCH_SETTLE or CONFIG.MISS_SETTLE)
	end

	return matchedCount, matchedTypes, turns, outcome
end

local function finishBoard(machine)
	if guiBoardBusy() then
		return false, "gui"
	end

	watchingFinish = true
	fire("RevealAll")
	waitFor(function()
		return revealCount >= machine.numTiles
	end, CONFIG.REVEAL_ALL_TIMEOUT)
	task.wait(CONFIG.FINISH_SETTLE)

	if guiBoardBusy() then
		watchingFinish = false
		return false, "gui"
	end

	fire("Finish")
	task.wait(CONFIG.FINISH_SETTLE)

	local deadline = os.clock() + math.max(0, CONFIG.FINISH_TIMEOUT - CONFIG.FINISH_SETTLE)
	while os.clock() < deadline do
		local sawMemoryReward = false
		for _, reward in ipairs(boardRewards) do
			if reward.source == "Memory Match" then
				sawMemoryReward = true
				break
			end
		end
		if sawMemoryReward then
			task.wait(0.5)
			break
		end
		task.wait(0.1)
	end

	watchingFinish = false
	return true, "ok"
end

local function playMachine(machine)
	if guiBoardBusy() then
		return "busy"
	end

	local stats = getStats()
	if not stats then
		return "no_stats"
	end

	local toyTimes = type(stats.ToyTimes) == "table" and stats.ToyTimes or {}
	local beforeToyTime = toyTimes[machine.name]
	local turns = effectiveTurns(machine.info, stats)

	log("%s claiming (type=%s cost=%s cd=%s turns=%d)", machine.name, machine.gameType, tostring(machine.playCost), fmtTime(machine.cooldown), turns)
	ToyEvent:FireServer(machine.name)

	local accepted = false
	local afterToyTime = nil
	local acceptDeadline = os.clock() + CONFIG.TOY_ACCEPT_TIMEOUT
	while os.clock() < acceptDeadline do
		task.wait(0.1)
		if guiBoardBusy() then
			return "busy"
		end
		local fresh = getStats()
		if fresh and type(fresh.ToyTimes) == "table" then
			local value = fresh.ToyTimes[machine.name]
			if value ~= nil and value ~= beforeToyTime then
				accepted = true
				afterToyTime = value
				break
			end
		end
	end

	if not accepted then
		log("%s ToyEvent not accepted; skipping board", machine.name)
		return "rejected"
	end

	log("%s accepted (ToyTime %s -> %s)", machine.name, tostring(beforeToyTime), tostring(afterToyTime))

	if guiBoardBusy() then
		return "accepted_busy"
	end

	-- Small settle so the server validation is fully committed before Start.
	task.wait(0.5)
	if guiBoardBusy() then
		return "accepted_busy"
	end

	table.clear(revealed)
	revealCount = 0
	boardRewards = {}
	boardAlerts = {}
	playing = true

	fire("Start", { GameType = machine.gameType })
	task.wait(CONFIG.START_SETTLE)

	local matchedCount, matchedTypes, turnsDone, outcome = solveBoard(machine, turns)

	if outcome == "gui" then
		playing = false
		watchingFinish = false
		log("%s local GUI board opened mid-play; yielding without sending Finish", machine.name)
		return "accepted_busy"
	end

	local finished = false
	if outcome == "stalled" then
		log("%s solver stalled at turn %d/%d; closing board", machine.name, turnsDone, turns)
	end
	local finishOk, finishOutcome = finishBoard(machine)
	finished = finishOk and outcome ~= "gui"
	if finishOutcome == "gui" then
		playing = false
		watchingFinish = false
		log("%s local GUI board opened before Finish; yielding", machine.name)
		return "accepted_busy"
	end

	playing = false
	watchingFinish = false

	local typeParts = {}
	for tileType, count in pairs(matchedTypes) do
		table.insert(typeParts, string.format("%sx%d", tostring(tileType), count))
	end
	local rewardParts = {}
	for _, reward in ipairs(boardRewards) do
		table.insert(rewardParts, string.format("%s/%s x%s", tostring(reward.category), tostring(reward.type), tostring(reward.amount)))
	end
	log(
		"%s done matched=%d/%d turns=%d types=%s rewards=%s alerts=%d %s",
		machine.name,
		matchedCount,
		turns,
		turnsDone,
		#typeParts > 0 and table.concat(typeParts, ",") or "none",
		#rewardParts > 0 and table.concat(rewardParts, ",") or "none",
		#boardAlerts,
		finished and "ok" or ("incomplete:" .. tostring(outcome))
	)

	return finished and "played" or "accepted_failed"
end

-- Global listeners (passive; also must exist before any board starts).
local mmConnection = MemoryMatchEvent.OnClientEvent:Connect(function(packet)
	if not playing then
		return
	end
	if type(packet) ~= "table" or packet.Action ~= "RevealTile" then
		return
	end
	local index = packet.TileIndex
	if index == nil then
		return
	end
	if revealed[index] == nil then
		revealCount += 1
	end
	revealed[index] = packet.TileType
end)

local packConnection = nil
local packEvent = EventsFolder:WaitForChild("ServerItemPackEvent", 5)
if packEvent then
	packConnection = packEvent.OnClientEvent:Connect(function(action, pack)
		if not playing and not watchingFinish then
			return
		end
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
		table.insert(boardRewards, {
			action = action,
			category = category,
			type = packType,
			amount = amount,
			source = source,
		})
	end)
end

local alertConnection = nil
local alertEvent = EventsFolder:WaitForChild("ReceiveAlert", 5)
if alertEvent then
	alertConnection = alertEvent.OnClientEvent:Connect(function(message)
		if watchingFinish and #boardAlerts < 8 then
			table.insert(boardAlerts, tostring(message))
		end
	end)
end

local stopRequested = false
local previous = getgenv and getgenv().__atlas_mm_auto
if previous and type(previous) == "table" and type(previous.stop) == "function" then
	pcall(previous.stop)
end

local handle = {
	running = true,
	stopping = false,
}
function handle.stop()
	stopRequested = true
	handle.stopping = true
end
function handle.status()
	if not handle.running then
		return "stopped"
	elseif handle.stopping then
		return "stopping"
	elseif playing then
		return "playing"
	end
	return "waiting"
end
if getgenv then
	getgenv().__atlas_mm_auto = handle
end

local function cleanup()
	if packConnection then
		packConnection:Disconnect()
	end
	if alertConnection then
		alertConnection:Disconnect()
	end
	mmConnection:Disconnect()
	handle.running = false
end

local function main()
	setupMachines()

	local stats0 = getStats()
	local waitStart = os.clock()
	while not stats0 and os.clock() - waitStart < 15 and not stopRequested do
		task.wait(0.5)
		stats0 = getStats()
	end
	local now0 = Workspace:GetServerTimeNow()
	for _, machine in ipairs(MACHINES) do
		if not machine.toy then
			log("%s: machine not found", machine.name)
		elseif not machine.info then
			log("%s: missing GameType config (%s)", machine.name, tostring(machine.gameType))
		else
			local last = stats0 and type(stats0.ToyTimes) == "table" and tonumber(stats0.ToyTimes[machine.name]) or nil
			local state
			if last == nil then
				state = CONFIG.PLAY_UNUSED and "unused (will attempt)" or "unused (skipped; PLAY_UNUSED=false)"
			else
				local remaining = (last + machine.cooldown) - now0
				state = remaining > 0 and ("ready in " .. fmtTime(remaining)) or "READY"
			end
			local reqOk, reqReason = requirementsOk(machine, stats0)
			log(
				"%s: type=%s cd=%s cost=%s turns=%d %s%s",
				machine.name,
				machine.gameType,
				fmtTime(machine.cooldown),
				tostring(machine.playCost),
				stats0 and effectiveTurns(machine.info, stats0) or 0,
				state,
				reqOk and "" or (" | req blocked: " .. tostring(reqReason))
			)
		end
	end

	local backoffUntil = {}
	local backoffCount = {}
	local lastStatus = {}
	local lastLoggedAt = {}

	while not stopRequested do
		local stats = getStats()
		if not stats then
			task.wait(0.5)
			continue
		end

		if guiBoardBusy() then
			task.wait(1.0)
			continue
		end

		local now = Workspace:GetServerTimeNow()
		local clock = os.clock()
		local candidate = nil
		local toyTimes = type(stats.ToyTimes) == "table" and stats.ToyTimes or {}

		for _, machine in ipairs(MACHINES) do
			if machine.toy and machine.info then
				local last = tonumber(toyTimes[machine.name])
				local eligible = last ~= nil or CONFIG.PLAY_UNUSED
				local status
				if not eligible then
					status = "unused"
				else
					local readyAt = (last or 0) + (machine.cooldown or 0)
					local blockedUntil = backoffUntil[machine.name] or 0
					local reqOk, reqReason, reqDetail = requirementsOk(machine, stats)
					local nightBlocked = false
					if CONFIG.NIGHT_ONLY and machine.gameType == "Night" then
						local clockTime = Lighting.ClockTime
						if not (clockTime >= 19 or clockTime <= 5) then
							nightBlocked = true
						end
					end

					if not reqOk then
						status = "req:" .. tostring(reqReason)
					elseif nightBlocked then
						status = "day"
					elseif clock < blockedUntil then
						status = "backoff"
					elseif now >= readyAt then
						status = "ready"
						if not candidate then
							candidate = machine
						end
					else
						status = "cooldown"
						-- Log the cooldown entry once per reset cycle.
						if lastLoggedAt[machine.name] ~= readyAt then
							lastLoggedAt[machine.name] = readyAt
							log("%s: next reset in %s", machine.name, fmtTime(readyAt - now))
						end
					end
				end

				if status ~= lastStatus[machine.name] then
					local previousStatus = lastStatus[machine.name]
					lastStatus[machine.name] = status
					if status == "ready" and previousStatus ~= "ready" then
						log("%s: off cooldown", machine.name)
					elseif string.sub(status, 1, 4) == "req:" then
						local detail = reqDetail and (" (" .. tostring(reqDetail) .. ")") or ""
						log("%s: waiting (%s)%s", machine.name, string.sub(status, 5), detail)
					elseif status == "day" then
						log("%s: waiting for night", machine.name)
					elseif status == "backoff" then
						log("%s: backing off", machine.name)
					elseif status == "unused" then
						log("%s: unused (skipped; PLAY_UNUSED=false)", machine.name)
					end
				end
			end
		end

		if candidate then
			local result = playMachine(candidate)
			if result == "played" or result == "accepted_busy" or result == "accepted_failed" then
				backoffCount[candidate.name] = nil
				backoffUntil[candidate.name] = nil
			elseif result == "rejected" then
				local count = (backoffCount[candidate.name] or 0) + 1
				backoffCount[candidate.name] = count
				local delay = math.min(CONFIG.BACKOFF_BASE * (2 ^ (count - 1)), CONFIG.BACKOFF_MAX)
				backoffUntil[candidate.name] = os.clock() + delay
				log("%s: retry in %s", candidate.name, fmtTime(delay))
			elseif result == "busy" or result == "gui" then
				backoffUntil[candidate.name] = os.clock() + 3
			else
				backoffUntil[candidate.name] = os.clock() + CONFIG.BACKOFF_BASE
			end
			task.wait(0.5)
		else
			task.wait(CONFIG.POLL)
		end
	end

	cleanup()
end

task.spawn(function()
	local ok, err = xpcall(main, function(e)
		return debug.traceback(tostring(e), 2)
	end)
	if not ok then
		log("fatal: %s", tostring(err))
		cleanup()
	end
end)

return handle
