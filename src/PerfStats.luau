--!strict

local RunService = game:GetService("RunService")
local Players = game:GetService("Players")

type Sample = {
	stepMs: number,
	renderMs: number,
	processed: number,
}

export type PerfConfig = {
	textSize: number?,
	textColor: Color3?,
	position: UDim2?,
}

export type PerfHandle = {
	detach: (self: PerfHandle) -> (),
}

local WINDOW = 120
local UI_INTERVAL = 0.25
local BLOCK_HEIGHT = 170

local function fmt(n: number, digits: number): string
	if n ~= n then
		return "?"
	end
	return string.format("%." .. digits .. "f", n)
end

local function makeGui(name: string, textSize: number, textColor: Color3, position: UDim2?): ScreenGui
	local gui = Instance.new("ScreenGui")
	gui.Name = name
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 100
	local label = Instance.new("TextLabel")
	label.Name = "Stats"
	label.BackgroundTransparency = 1
	label.TextColor3 = textColor
	label.TextSize = textSize
	label.Font = Enum.Font.RobotoMono
	label.TextXAlignment = Enum.TextXAlignment.Left
	label.TextYAlignment = Enum.TextYAlignment.Top
	label.Text = ""
	label.Position = position or UDim2.fromOffset(12, 12)
	label.Size = UDim2.fromOffset(420, 160)
	label.Parent = gui
	return gui
end

local PerfStats = {}
local attachCount = 0

function PerfStats.attach(target: any, config: PerfConfig?): PerfHandle?
	local eng = if typeof(target) == "table" and target.engine ~= nil then target.engine else target
	if eng == nil or typeof(eng.step) ~= "function" then
		warn("[PerfStats] attach: no engine found (pass a Caster or the engine table)")
		return nil
	end

	local cfg: PerfConfig = config or {}
	local textSize = cfg.textSize or 14
	local textColor = cfg.textColor or Color3.new(1, 1, 1)
	attachCount += 1
	local guiName = "BallisticCastPerf" .. attachCount
	local position = cfg.position or UDim2.fromOffset(12, 12 + (attachCount - 1) * BLOCK_HEIGHT)

	local samples: { Sample } = {}
	local writeIdx = 0
	local totalSpawned = 0
	local hitsThisWindow = 0
	local expiresThisWindow = 0
	local windowStart = os.clock()
	local fpsAccum = 0
	local fpsFrames = 0
	local lastRenderMs = 0
	local detached = false

	local origRender: any = eng.render
	local rendererTimed = typeof(origRender) == "function"
	if rendererTimed then
		eng.render = function(...: any): any
			local t0 = os.clock()
			local result = (origRender :: any)(...)
			lastRenderMs = (os.clock() - t0) * 1000
			return result
		end
	end

	local origSpawn: any = eng.spawn
	if typeof(origSpawn) == "function" then
		eng.spawn = function(...: any): any
			local result = (origSpawn :: any)(...)
			if result ~= nil then
				totalSpawned += 1
			end
			return result
		end
	end

	local origStep: any = eng.step
	if typeof(origStep) == "function" then
		eng.step = function(dt: number, ...: any): any
			local t0 = os.clock()
			local result = (origStep :: any)(dt, ...)
			local stepMs = (os.clock() - t0) * 1000

			fpsAccum += dt
			fpsFrames += 1

			writeIdx += 1
			samples[((writeIdx - 1) % WINDOW) + 1] = {
				stepMs = stepMs,
				renderMs = lastRenderMs,
				processed = if typeof(result) == "number" then result else 0,
			}
			return result
		end
	end

	local signalConns: { RBXScriptConnection } = {}
	if target ~= eng and target.Hit ~= nil then
		local c1 = target.Hit:Connect(function()
			hitsThisWindow += 1
		end)
		local c2 = target.Expired:Connect(function()
			expiresThisWindow += 1
		end)
		table.insert(signalConns, c1)
		table.insert(signalConns, c2)
	end

	local labels: { TextLabel } = {}
	local guis: { ScreenGui } = {}
	local playerConns: { RBXScriptConnection } = {}

	local function addForPlayer(player: Player)
		local playerGui = player:FindFirstChildOfClass("PlayerGui")
		if playerGui == nil then
			return
		end
		local gui = makeGui(guiName, textSize, textColor, position)
		local label = gui:FindFirstChild("Stats") :: TextLabel
		gui.Parent = playerGui
		table.insert(labels, label)
		table.insert(guis, gui)
	end

	if RunService:IsClient() then
		local player = Players.LocalPlayer
		if player ~= nil then
			addForPlayer(player)
		end
	else
		for _, p in Players:GetPlayers() do
			addForPlayer(p)
		end
		table.insert(playerConns, Players.PlayerAdded:Connect(addForPlayer))
	table.insert(playerConns, Players.PlayerRemoving:Connect(function(p)
			local playerGui = p:FindFirstChildOfClass("PlayerGui")
			if playerGui == nil then
				return
			end
			local gui = playerGui:FindFirstChild(guiName)
			if gui ~= nil then
				gui:Destroy()
			end
			for i = #guis, 1, -1 do
				if guis[i].Parent == nil then
					table.remove(guis, i)
					table.remove(labels, i)
				end
			end
		end))
	end

	local function compute(): (number, number, number, number, number)
		local n = math.min(writeIdx, WINDOW)
		if n == 0 then
			return 0, 0, 0, 0, 0
		end
		local stepSum = 0
		local stepMax = 0
		local renderSum = 0
		local renderMax = 0
		local procLatest = 0
		for i = 1, n do
			local s = samples[i]
			if s ~= nil then
				stepSum += s.stepMs
				if s.stepMs > stepMax then
					stepMax = s.stepMs
				end
				renderSum += s.renderMs
				if s.renderMs > renderMax then
					renderMax = s.renderMs
				end
				procLatest = s.processed
			end
		end
		return stepSum / n, stepMax, renderSum / n, renderMax, procLatest
	end

	local conn = RunService.Heartbeat:Connect(function()
		if detached then
			return
		end
		if os.clock() - windowStart < UI_INTERVAL then
			return
		end

		local stepAvg, stepMax, renderAvg, renderMax, processed = compute()
		local fps = if fpsAccum > 0 then fpsFrames / fpsAccum else 0
		local windowSec = math.max(os.clock() - windowStart, 1e-6)
		local hitsPerSec = hitsThisWindow / windowSec
		local expiresPerSec = expiresThisWindow / windowSec

		local text = table.concat({
			string.format("fps %s  projectiles %d", fmt(fps, 0), processed),
			string.format("step   avg %s ms  max %s ms", fmt(stepAvg, 3), fmt(stepMax, 3)),
			string.format("render avg %s ms  max %s ms", fmt(renderAvg, 3), fmt(renderMax, 3)),
			string.format("hits/s %s  expires/s %s  spawned %d", fmt(hitsPerSec, 1), fmt(expiresPerSec, 1), totalSpawned),
		}, "\n")

		for i = #labels, 1, -1 do
			local label = labels[i]
			if label.Parent == nil then
				table.remove(labels, i)
				table.remove(guis, i)
			else
				label.Text = text
			end
		end

		hitsThisWindow = 0
		expiresThisWindow = 0
		windowStart = os.clock()
		fpsAccum = 0
		fpsFrames = 0
		end)

	local handle: PerfHandle = {
		detach = function()
			if detached then
				return
			end
			detached = true
			conn:Disconnect()
			for _, c in signalConns do
				c:Disconnect()
			end
			for _, c in playerConns do
				c:Disconnect()
			end
			for _, g in guis do
				g:Destroy()
			end
			if typeof(origSpawn) == "function" then
				eng.spawn = origSpawn
			end
			if typeof(origStep) == "function" then
				eng.step = origStep
			end
			if rendererTimed then
				eng.render = origRender
			end
		end,
	}
	return handle
end

return PerfStats