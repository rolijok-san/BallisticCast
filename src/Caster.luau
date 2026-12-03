--!strict
--!native
--[[
 crimoFD 2026 presents...
oooooooooo.        .o.       ooooo        ooooo        ooooo  .oooooo..o ooooooooooooo ooooo   .oooooo.     .oooooo.         .o.        .oooooo..o ooooooooooooo 
`888'   `Y8b      .888.      `888'        `888'        `888' d8P'    `Y8 8'   888   `8 `888'  d8P'  `Y8b   d8P'  `Y8b       .888.      d8P'    `Y8 8'   888   `8 
 888     888     .8"888.      888          888          888  Y88bo.           888       888  888          888              .8"888.     Y88bo.           888      
 888oooo888'    .8' `888.     888          888          888   `"Y8888o.       888       888  888          888             .8' `888.     `"Y8888o.       888      
 888    `88b   .88ooo8888.    888          888          888       `"Y8b      888       888  888          888            .88ooo8888.        `"Y8b      888      
 888    .88P  .8'     `888.   888       o  888       o  888  oo     .d8P      888       888  `88b    ooo  `88b    ooo   .8'     `888.  oo     .d8P      888      
o888bood8P'  o88o     o8888o o888ooooood8 o888ooooood8 o888o 8""88888P'      o888o     o888o  `Y8bood8P'   `Y8bood8P'  o88o     o8888o 8""88888P'      o888o     

   friendly front-end over the BallisticCast engine :3
   
This wrapper only marshals arguments and forwards events; all simulation stays inside the engine's buffers (SoA, closed-form trajectories, swept collision). For advanced use (spawn batch wires, hit claims, resync), access "caster.engine" directly.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]

local RunService = game:GetService("RunService")

local BallisticCast = require(script.Parent.BallisticCast)
local Types = require(script.Parent.Types)

type PerfStatsModule = {
	attach: (caster: any, opts: { textSize: number?, textColor: Color3? }?) -> any,
}

local PerfStats: PerfStatsModule? = (function(): PerfStatsModule?
	local parent = script.Parent
	local mod = if parent ~= nil then parent:FindFirstChild("PerfStats") else nil
	if mod ~= nil and mod:IsA("ModuleScript") then
		return (require :: (Instance) -> any)(mod) :: PerfStatsModule
	end
	return nil
end)()

export type DebugVerbosity = "Off" | "Errors" | "Verbose"

type DebugSink = {
	configure: (level: DebugVerbosity, trajectories: boolean?, wireStats: boolean?) -> (),
}

local function resolveDebug(): DebugSink?
	local parent = script.Parent
	local mod = if parent ~= nil then parent:FindFirstChild("Debug") else nil
	if mod ~= nil and mod:IsA("ModuleScript") then
		return (require :: (Instance) -> any)(mod) :: DebugSink
	end
	return nil
end

local DebugModule: DebugSink? = resolveDebug()

export type CasterConfig = {
	drag: number?,
	lifetime: number?,
	capacity: number?,
	hitboxCellSize: number?,
	worldCellSize: number?,
	useActors: boolean?,
	enableRenderer: boolean?,
	renderContainer: Instance?,
	renderTemplate: BasePart?,
	renderOptions: any?,
	maxChordLength: number?,
	sagittaEpsilon: number?,
	maxSplits: number?,
	pierceCap: number?,
	ricochetCap: number?,
	reentryEpsilon: number?,
	defaultProjRadius: number?,
	defaultCastShape: Types.CastShape?,
	defaultCastSize: Vector3?,
	initialTime: number?,
	maxResyncDesyncSec: number?,
	resyncMinIntervalSec: number?,
	rewindWindowSec: number?,
	rewindSlack: number?,
	maxClaimsPerSec: number?,
	maxResyncDriftStuds: number?,
	maxResyncVelDrift: number?,
	maxResyncTotalDriftStuds: number?,
	maxResyncTotalVelDrift: number?,
	spall: BallisticCast.SpallConfig?,
	debugVerbosity: DebugVerbosity?,
	debugTrajectories: boolean?,
	debugWireStats: boolean?,
	perfStats: boolean?,
	perfTextSize: number?,
	perfTextColor: Color3?,
}

export type FireOverrides = {
	drag: number?,
	lifetime: number?,
	gravity: Vector3?,
	startTime: number?,
	flags: number?,
	localId: number?,
	castShape: Types.CastShape?,
	castSize: Vector3?,
}

export type Connection = {
	Disconnect: (self: Connection) -> (),
}

export type Signal<T...> = {
	Connect: (self: Signal<T...>, fn: (T...) -> ()) -> Connection,
}

type InternalSignal<T...> = Signal<T...> & {
	_fire: (T...) -> (),
	_clear: () -> (),
}

export type Caster = {
	engine: BallisticCast.BallisticCastEngine,
	drag: number,
	lifetime: number,
	Hit: Signal<Caster, Types.ProjectileHandle, Types.HitCandidate>,
	Expired: Signal<Caster, Types.ProjectileHandle>,
	Fire: (
		self: Caster,
		origin: Vector3,
		direction: Vector3,
		speed: number,
		overrides: FireOverrides?
	) -> Types.ProjectileHandle?,
	IsAlive: (self: Caster, handle: Types.ProjectileHandle) -> boolean,
	PositionAt: (self: Caster, handle: Types.ProjectileHandle) -> Vector3?,
	Despawn: (self: Caster, handle: Types.ProjectileHandle) -> boolean,
	SetDebug: (self: Caster, level: DebugVerbosity, trajectories: boolean?, wireStats: boolean?) -> (),
	Destroy: (self: Caster) -> (),
}

type CasterState = {
	engine: BallisticCast.BallisticCastEngine?,
	drag: number,
	lifetime: number,
	Hit: Signal<Caster, Types.ProjectileHandle, Types.HitCandidate>,
	Expired: Signal<Caster, Types.ProjectileHandle>,
	_hitSignal: InternalSignal<Caster, Types.ProjectileHandle, Types.HitCandidate>,
	_expireSignal: InternalSignal<Caster, Types.ProjectileHandle>,
	_heartbeat: RBXScriptConnection?,
	_perf: any,
}

type ListenerEntry<T...> = {
	fn: (T...) -> (),
	active: boolean,
}

local function createSignal<T...>(): InternalSignal<T...>
	local entries: { ListenerEntry<T...> } = {}
	local activeCount = 0
	local snapshot: { ListenerEntry<T...> }? = nil
	local dirty = false

	local function getSnapshot(): { ListenerEntry<T...> }
		if not dirty and snapshot ~= nil then
			return snapshot
		end
		if activeCount == 0 then
			table.clear(entries)
			snapshot = {}
			dirty = false
			return snapshot :: { ListenerEntry<T...> }
		end
		local nextSnap: { ListenerEntry<T...> } = table.create(activeCount) :: any
		local writeIdx = 0
		local readIdx = 0
		for i = 1, #entries do
			local entry = entries[i]
			if entry.active then
				writeIdx += 1
				entries[writeIdx] = entry
				nextSnap[writeIdx] = entry
				readIdx = writeIdx
			end
		end
		for i = readIdx + 1, #entries do
			entries[i] = nil :: any
		end
		snapshot = nextSnap
		dirty = false
		return nextSnap
	end

	local function connect(_self: Signal<T...>, fn: (T...) -> ()): Connection
		local entry: ListenerEntry<T...> = {
			fn = fn,
			active = true,
		}
		entries[#entries + 1] = entry
		activeCount += 1
		dirty = true

		local conn: Connection = {
			Disconnect = function(_conn: Connection)
				if not entry.active then
					return
				end
				entry.active = false
				activeCount -= 1
				dirty = true
			end,
		}
		return conn
	end

	local function fire(...: T...)
		if activeCount == 0 then
			return
		end
		local snap = getSnapshot()
		for i = 1, #snap do
			local entry = snap[i]
			if entry.active then
				entry.fn(...)
			end
		end
	end

	local function clear()
		for i = 1, #entries do
			entries[i].active = false
			entries[i] = nil :: any
		end
		activeCount = 0
		snapshot = {}
		dirty = false
	end

	return {
		Connect = connect,
		_fire = fire,
		_clear = clear,
	}
end

local CasterImpl = {}

function CasterImpl.Fire(
	self: CasterState,
	origin: Vector3,
	direction: Vector3,
	speed: number,
	overrides: FireOverrides?
): Types.ProjectileHandle?
	if self.engine == nil then
		return nil
	end
	local o: FireOverrides = if overrides ~= nil then overrides else {}
	local mag = direction.Magnitude
	if not (mag > 0) then
		return nil
	end
	local vel = direction / mag * speed
	local size = o.castSize
	local gravOverride = o.gravity
	local lifeOverride: number = if o.lifetime ~= nil then o.lifetime else self.lifetime
	local dragOverride: number = if o.drag ~= nil then o.drag else self.drag

	return self.engine.spawn({
		position = vector.create(origin.X, origin.Y, origin.Z),
		velocity = vector.create(vel.X, vel.Y, vel.Z),
		drag = dragOverride,
		gravity = if gravOverride ~= nil
			then vector.create(gravOverride.X, gravOverride.Y, gravOverride.Z)
			else nil,
		lifetime = lifeOverride,
		startTime = o.startTime,
		flags = o.flags,
		localId = o.localId,
		castShape = o.castShape,
		castSize = if size ~= nil then vector.create(size.X, size.Y, size.Z) else nil,
	})
end

function CasterImpl.IsAlive(self: CasterState, handle: Types.ProjectileHandle): boolean
	return self.engine ~= nil and self.engine.isAlive(handle)
end

function CasterImpl.PositionAt(self: CasterState, handle: Types.ProjectileHandle): Vector3?
	if self.engine == nil then
		return nil
	end
	local pos = self.engine.positionAt(handle)
	if pos == nil then
		return nil
	end
	return Vector3.new(pos.x, pos.y, pos.z)
end

function CasterImpl.Despawn(self: CasterState, handle: Types.ProjectileHandle): boolean
	return self.engine ~= nil and self.engine.despawn(handle)
end

function CasterImpl.SetDebug(
	_self: CasterState,
	level: DebugVerbosity,
	trajectories: boolean?,
	wireStats: boolean?
): ()
	if DebugModule ~= nil then
		DebugModule.configure(level, trajectories, wireStats)
	end
end

function CasterImpl.Destroy(self: CasterState): ()
	if self._heartbeat ~= nil then
		self._heartbeat:Disconnect()
		self._heartbeat = nil
	end
	if self._hitSignal ~= nil then
		self._hitSignal._clear()
	end
	if self._expireSignal ~= nil then
		self._expireSignal._clear()
	end
	if self._perf ~= nil then
		self._perf.detach()
		self._perf = nil
	end
	local engine = self.engine
	local pool = if engine ~= nil then engine.scheduler.pool else nil
	if pool ~= nil then
		pool.destroy()
	end
	local renderer = if engine ~= nil then engine.renderer else nil
	if renderer ~= nil then
		renderer.clearAll()
	end
	self.engine = nil
end

local CasterMetatable = {
	__index = CasterImpl,
}

local Caster = {}

function Caster.new(config: CasterConfig?): Caster
	local cfg: CasterConfig = config or {}

	if DebugModule ~= nil then
		DebugModule.configure(
			if cfg.debugVerbosity ~= nil then cfg.debugVerbosity else "Off",
			cfg.debugTrajectories,
			cfg.debugWireStats
		)
	end

	local hitSignal = createSignal() :: InternalSignal<Caster, Types.ProjectileHandle, Types.HitCandidate>
	local expireSignal = createSignal() :: InternalSignal<Caster, Types.ProjectileHandle>

	local defaultSize = cfg.defaultCastSize
	local engineCfg: BallisticCast.BallisticCastConfig = {
		capacity = cfg.capacity,
		hitboxCellSize = cfg.hitboxCellSize,
		worldCellSize = cfg.worldCellSize,
		useActors = cfg.useActors,
		enableRenderer = cfg.enableRenderer,
		renderContainer = cfg.renderContainer,
		renderTemplate = cfg.renderTemplate,
		renderOptions = cfg.renderOptions,
		maxChordLength = cfg.maxChordLength,
		sagittaEpsilon = cfg.sagittaEpsilon,
		maxSplits = cfg.maxSplits,
		pierceCap = cfg.pierceCap,
		ricochetCap = cfg.ricochetCap,
		reentryEpsilon = cfg.reentryEpsilon,
		defaultProjRadius = cfg.defaultProjRadius,
		defaultCastShape = cfg.defaultCastShape,
		defaultCastSize = if defaultSize ~= nil then vector.create(defaultSize.X, defaultSize.Y, defaultSize.Z) else nil,
		initialTime = cfg.initialTime,
		maxResyncDesyncSec = cfg.maxResyncDesyncSec,
		resyncMinIntervalSec = cfg.resyncMinIntervalSec,
		rewindWindowSec = cfg.rewindWindowSec,
		rewindSlack = cfg.rewindSlack,
		maxClaimsPerSec = cfg.maxClaimsPerSec,
		maxResyncDriftStuds = cfg.maxResyncDriftStuds,
		maxResyncVelDrift = cfg.maxResyncVelDrift,
		maxResyncTotalDriftStuds = cfg.maxResyncTotalDriftStuds,
		maxResyncTotalVelDrift = cfg.maxResyncTotalVelDrift,
		spall = cfg.spall,
	}

	local engineInstance: any = BallisticCast.new(engineCfg)
	local dragVal = if cfg.drag ~= nil then cfg.drag else 0
	local lifeVal = if cfg.lifetime ~= nil then cfg.lifetime else 5
	local hasRenderer = cfg.enableRenderer == true and engineInstance.renderer ~= nil

	-- Methods resolve via CasterMetatable.__index to avoid per-instance closure/field bloat.
	local state: CasterState = {
		engine = engineInstance,
		drag = dragVal,
		lifetime = lifeVal,
		Hit = hitSignal,
		Expired = expireSignal,
		_hitSignal = hitSignal,
		_expireSignal = expireSignal,
		_heartbeat = nil,
		_perf = nil,
	}

	local objAsCaster: Caster = (setmetatable(state, CasterMetatable) :: any) :: Caster

	local function onHit(handle: Types.ProjectileHandle, hit: Types.HitCandidate)
		hitSignal._fire(objAsCaster, handle, hit)
	end
	local function onExpire(handle: Types.ProjectileHandle)
		expireSignal._fire(objAsCaster, handle)
	end

	state._heartbeat = RunService.Heartbeat:Connect(function(dt: number)
		local eng = state.engine
		if eng == nil then
			return
		end
		local remaining = math.min(dt, 1)
		while remaining > 0 and state.engine ~= nil do
			eng.step(math.min(remaining, 0.1), onHit, onExpire)
			remaining -= 0.1
		end
		if hasRenderer then
			eng.render()
		end
	end)

	if cfg.perfStats == true and PerfStats ~= nil then
		state._perf = PerfStats.attach(objAsCaster, {
			textSize = cfg.perfTextSize,
			textColor = cfg.perfTextColor,
		})
	end

	return objAsCaster
end

return Caster