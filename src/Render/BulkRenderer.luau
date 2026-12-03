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

    Dense visible projectile part/CFrame packing and workspace:BulkMoveTo renderer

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
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
SOFTWARE.
]]

local Types = require(script.Parent.Parent.Types)
local ClosedFormLTI = require(script.Parent.Parent.Math.ClosedFormLTI)
local EntityStoreModule = require(script.Parent.Parent.Core.EntityStore)

export type LodTier = "HOT" | "WARM" | "COLD"
export type WarmRenderMode = "Step" | "Compact"
export type ColdRenderMode = "Step" | "Cull"

export type BulkRenderer = {
	container: Instance?,
	template: BasePart?,
	partByKey: { [number]: BasePart },
	stampByKey: { [number]: number },
	tierByKey: { [number]: LodTier },
	frameStamp: number,
	pool: { BasePart },
	partsBatch: { Instance },
	cframesBatch: { CFrame },
	setContainer: (parent: Instance?) -> (),
	setTemplate: (partTemplate: BasePart?) -> (),
	acquirePart: (key: number) -> BasePart?,
	releasePart: (key: number) -> (),
	clearAll: () -> (),
	syncFromEntityStore: (entityStore: EntityStoreModule.EntityStore, now: number) -> number,
}

export type RenderOptions = {
	cullDistance: number?,
	cullOffscreen: boolean?,
	frustumPad: number?,
	tracerMode: ("Part" | "Beam")?,
	parkCFrame: CFrame?,
	bulkMoveChunk: number?,
	lodDistance: number?,
	warmDistance: number?,
	coldDistance: number?,
	warmStride: number?,
	coldStride: number?,
	warmMode: WarmRenderMode?,
	coldMode: ColdRenderMode?,
	warmScale: number?,
}

type Tracer = {
	tail: Attachment,
	head: Attachment,
	beam: Beam,
	on: boolean,
}

local BulkRendererModule = {}

local GEN_RADIX = 4294967296 -- 2^32, matching EntityStore's 32-bit generation wrap
local MAX_EXACT_SAFE_INT = 9007199254740991 -- 2^53 - 1 (IEEE-754 exact integer limit)

local function packKey(slot: number, gen: number): number
	local gMod = gen % GEN_RADIX
	local key = slot * GEN_RADIX + gMod
	if key > MAX_EXACT_SAFE_INT then
		return (slot * 2654435761 + gMod) % MAX_EXACT_SAFE_INT
	end
	return key
end

BulkRendererModule.packKey = packKey

local function makeDefaultTemplate(): BasePart
	local p = Instance.new("Part")
	p.Name = "BallisticProjectile"
	p.Size = Vector3.new(0.2, 0.2, 2)
	p.Anchored = true
	p.CanCollide = false
	p.CanTouch = false
	p.CanQuery = false
	p.CastShadow = false
	p.Material = Enum.Material.Neon
	return p
end

local function applyTemplateToBeam(beam: Beam, partTemplate: BasePart): ()
	local width = partTemplate.Size.X
	beam.Color = ColorSequence.new(partTemplate.Color)
	beam.Width0 = width
	beam.Width1 = width
	beam.Transparency = NumberSequence.new(partTemplate.Transparency)
	beam.LightEmission = if partTemplate.Material == Enum.Material.Neon then 1 else 0
end

local function makeTracer(template: BasePart?): Tracer
	local tail = Instance.new("Attachment")
	local head = Instance.new("Attachment")
	local beam = Instance.new("Beam")
	beam.Attachment0 = tail
	beam.Attachment1 = head
	beam.FaceCamera = true
	beam.Segments = 1
	beam.Enabled = false
	if template ~= nil then
		applyTemplateToBeam(beam, template)
	end
	local terrain = workspace.Terrain
	tail.Parent = terrain
	head.Parent = terrain
	beam.Parent = tail
	return { tail = tail, head = head, beam = beam, on = false }
end

function BulkRendererModule.new(container: Instance?, template: BasePart?, options: RenderOptions?): BulkRenderer
	local resolvedTemplate = if template ~= nil then template else makeDefaultTemplate()
	local opts: RenderOptions = options or {}
	local cullDist = if opts.cullDistance ~= nil and opts.cullDistance > 0 then opts.cullDistance else 2000
	local cullDistSq = cullDist * cullDist
	local cullOffscreen = opts.cullOffscreen ~= false
	local frustumPad = if opts.frustumPad ~= nil and opts.frustumPad >= 0 then opts.frustumPad else 8
	local beamMode = opts.tracerMode == "Beam"
	local parkCF = if opts.parkCFrame ~= nil then opts.parkCFrame else CFrame.new(0, 100000, 0)
	local chunkSize = if opts.bulkMoveChunk ~= nil and opts.bulkMoveChunk >= 1 then math.floor(opts.bulkMoveChunk) else 3000

	local baseWarm = if opts.warmDistance ~= nil
		then opts.warmDistance
		elseif opts.lodDistance ~= nil then opts.lodDistance
		else 250
	local warmDist = if baseWarm > 0 then baseWarm else math.huge
	local warmDistSq = if warmDist < math.huge then warmDist * warmDist else math.huge

	local rawCold = if opts.coldDistance ~= nil then opts.coldDistance else math.max(warmDist * 2, cullDist * 0.5)
	local coldDist = if rawCold > warmDist then rawCold else warmDist
	local coldDistSq = if coldDist < math.huge then coldDist * coldDist else math.huge

	local warmStride = if opts.warmStride ~= nil and opts.warmStride >= 1 then math.floor(opts.warmStride) else 2
	local coldStride = if opts.coldStride ~= nil and opts.coldStride >= 1 then math.floor(opts.coldStride) else 4
	local warmMode: WarmRenderMode = opts.warmMode or "Step"
	local coldMode: ColdRenderMode = opts.coldMode or "Step"
	local warmScale = if opts.warmScale ~= nil and opts.warmScale > 0 then opts.warmScale else 0.5

	local parkSet: { [BasePart]: boolean } = {}
	local trailResetOnWake: { [BasePart]: boolean } = {}
	local trailsByPart: { [BasePart]: { Trail } } = {}
	local tracerByKey: { [number]: Tracer } = {}
	local tracerPool: { Tracer } = {}
	local baseSizeByPart: { [BasePart]: Vector3 } = {}
	local scaledPart: { [BasePart]: boolean } = {}

	local function getPartTrails(part: BasePart): { Trail }
		local cached = trailsByPart[part]
		if cached ~= nil then
			return cached
		end
		local list: { Trail } = {}
		for _, desc in part:GetDescendants() do
			if desc:IsA("Trail") then
				list[#list + 1] = desc
			end
		end
		trailsByPart[part] = list
		return list
	end

	local function disableAndClearTrails(part: BasePart): ()
		local trails = getPartTrails(part)
		for i = 1, #trails do
			local tr = trails[i]
			tr.Enabled = false
			tr:Clear()
		end
	end

	local function enableAndClearTrails(part: BasePart): ()
		local trails = getPartTrails(part)
		for i = 1, #trails do
			local tr = trails[i]
			tr:Clear()
			tr.Enabled = true
		end
	end

	local function classifyTier(dSq: number): LodTier
		if dSq <= warmDistSq then
			return "HOT"
		elseif dSq <= coldDistSq then
			return "WARM"
		end
		return "COLD"
	end

	local function shouldUpdateTier(tier: LodTier, slot: number, stamp: number): boolean
		if tier == "HOT" then
			return true
		elseif tier == "WARM" then
			return ((slot + stamp) % warmStride) == 0
		end
		return ((slot + stamp) % coldStride) == 0
	end

	local renderer: BulkRenderer = {
		container = container,
		template = resolvedTemplate,
		partByKey = {},
		stampByKey = {},
		tierByKey = {},
		frameStamp = 0,
		pool = {},
		partsBatch = {},
		cframesBatch = {},
		setContainer = nil :: any,
		setTemplate = nil :: any,
		acquirePart = nil :: any,
		releasePart = nil :: any,
		clearAll = nil :: any,
		syncFromEntityStore = nil :: any,
	}

	local function getBaseSize(part: BasePart): Vector3
		local cached = baseSizeByPart[part]
		if typeof(cached) == "Vector3" then
			return cached
		end
		local tpl = renderer.template
		local sz = if tpl ~= nil then tpl.Size else part.Size
		baseSizeByPart[part] = sz
		return sz
	end

	local function applyPartScale(part: BasePart, scale: number): ()
		local baseSz = getBaseSize(part)
		local targetSz: Vector3 = if math.abs(scale - 1) < 1e-4 then baseSz else (baseSz * scale :: any)
		if not (baseSz :: any):FuzzyEq(targetSz, 1e-6) or (typeof(part.Size) == "Vector3" and not (part.Size :: any):FuzzyEq(targetSz, 1e-6)) then
			part.Size = targetSz
		end
		scaledPart[part] = math.abs(scale - 1) >= 1e-4
	end

	local function acquireTracer(key: number): Tracer
		local existing = tracerByKey[key]
		if existing ~= nil then
			return existing
		end
		local count = #tracerPool
		local tracer: Tracer
		if count > 0 then
			tracer = tracerPool[count]
			tracerPool[count] = nil
		else
			tracer = makeTracer(renderer.template)
		end
		tracerByKey[key] = tracer
		return tracer
	end

	renderer.setContainer = function(parent: Instance?): ()
		renderer.container = parent
		for _, part in pairs(renderer.partByKey) do
			part.Parent = parent
		end
		for i = 1, #renderer.pool do
			renderer.pool[i].Parent = parent
		end
	end

	renderer.setTemplate = function(partTemplate: BasePart?): ()
		if partTemplate ~= nil then
			renderer.template = partTemplate
			table.clear(baseSizeByPart)
			for _, part in pairs(renderer.partByKey) do
				baseSizeByPart[part] = partTemplate.Size
				applyPartScale(part, 1)
			end
			for i = 1, #renderer.pool do
				local p = renderer.pool[i]
				baseSizeByPart[p] = partTemplate.Size
				applyPartScale(p, 1)
			end
			for _, tracer in pairs(tracerByKey) do
				applyTemplateToBeam(tracer.beam, partTemplate)
			end
			for i = 1, #tracerPool do
				applyTemplateToBeam(tracerPool[i].beam, partTemplate)
			end
		end
	end

	renderer.acquirePart = function(key: number): BasePart?
		local existing = renderer.partByKey[key]
		if typeof(existing) ~= "nil" then
			return existing
		end
		local part: BasePart
		local pooledCount = #renderer.pool
		if pooledCount > 0 then
			part = renderer.pool[pooledCount]
			renderer.pool[pooledCount] = nil
			parkSet[part] = nil
		else
			local base = renderer.template
			if typeof(base) == "nil" then
				return nil
			end
			part = base:Clone()
			part.Anchored = true
			part.CanCollide = false
			part.CanTouch = false
			part.CanQuery = false
			part.Parent = renderer.container
		end

		baseSizeByPart[part] = if renderer.template ~= nil then renderer.template.Size else part.Size
		applyPartScale(part, 1)
		disableAndClearTrails(part)
		trailResetOnWake[part] = true
		renderer.partByKey[key] = part
		return part
	end

	renderer.releasePart = function(key: number): ()
		local part = renderer.partByKey[key]
		if typeof(part) ~= "nil" then
			renderer.partByKey[key] = nil
			trailResetOnWake[part] = nil
			if scaledPart[part] then
				applyPartScale(part, 1)
			end
			disableAndClearTrails(part)
			parkSet[part] = true
			table.insert(renderer.pool, part)
		else
			local tracer = tracerByKey[key]
			if typeof(tracer) ~= "nil" then
				tracerByKey[key] = nil
				tracer.on = false
				tracer.beam.Enabled = false
				table.insert(tracerPool, tracer)
			end
		end
		renderer.stampByKey[key] = nil
		renderer.tierByKey[key] = nil
	end

	renderer.clearAll = function(): ()
		table.clear(parkSet)
		for key, part in pairs(renderer.partByKey) do
			renderer.partByKey[key] = nil
			renderer.stampByKey[key] = nil
			renderer.tierByKey[key] = nil
			trailResetOnWake[part] = nil
			if scaledPart[part] then
				applyPartScale(part, 1)
			end
			disableAndClearTrails(part)
			part.CFrame = parkCF
			table.insert(renderer.pool, part)
		end
		for key, tracer in pairs(tracerByKey) do
			tracerByKey[key] = nil
			renderer.stampByKey[key] = nil
			renderer.tierByKey[key] = nil
			tracer.on = false
			tracer.beam.Enabled = false
			table.insert(tracerPool, tracer)
		end
		table.clear(renderer.partsBatch)
		table.clear(renderer.cframesBatch)
	end

	local function flushBatch(n: number): ()
		local parts = renderer.partsBatch
		local cfs = renderer.cframesBatch
		for i = #parts, n + 1, -1 do
			parts[i] = nil
			cfs[i] = nil
		end
		workspace:BulkMoveTo(parts, cfs, Enum.BulkMoveMode.FireCFrameChanged)
	end

	local function applyTierVisuals(part: BasePart, tier: LodTier, prevTier: LodTier?): ()
		if prevTier == tier then
			return
		end
		if tier == "HOT" then
			applyPartScale(part, 1)
			if prevTier ~= nil then
				trailResetOnWake[part] = true
			end
		elseif tier == "WARM" then
			if warmMode == "Compact" then
				applyPartScale(part, warmScale)
				disableAndClearTrails(part)
			else
				applyPartScale(part, 1)
			end
		else
			if scaledPart[part] then
				applyPartScale(part, 1)
			end
			disableAndClearTrails(part)
		end
	end

	renderer.syncFromEntityStore = function(entityStore: EntityStoreModule.EntityStore, now: number): number
		local activeCount = entityStore.activeCount
		renderer.frameStamp += 1
		local stamp = renderer.frameStamp
		local stampByKey = renderer.stampByKey
		local tierByKey = renderer.tierByKey
		local partsBatch = renderer.partsBatch
		local cframesBatch = renderer.cframesBatch
		local batchCount = 0
		local drawn = 0

		local camera = workspace.CurrentCamera
		local cull = typeof(camera) ~= "nil"
		local cpx, cpy, cpz = 0, 0, 0
		local rx, ry, rz = 0, 0, 0
		local ux, uy, uz = 0, 0, 0
		local lx, ly, lz = 0, 0, 1
		local tanV, tanH = 0, 0
		if camera ~= nil then
			local camCF = camera.CFrame
			local cp = camCF.Position
			local r = camCF.RightVector
			local u = camCF.UpVector
			local l = camCF.LookVector
			cpx, cpy, cpz = cp.X, cp.Y, cp.Z
			rx, ry, rz = r.X, r.Y, r.Z
			ux, uy, uz = u.X, u.Y, u.Z
			lx, ly, lz = l.X, l.Y, l.Z
			tanV = math.tan(math.rad(camera.FieldOfView) * 0.5)
			local viewport = camera.ViewportSize
			tanH = tanV * viewport.X / math.max(viewport.Y, 1)
		end
		local tracerLen = 2
		if beamMode then
			local tpl = renderer.template
			if typeof(tpl) ~= "nil" then
				tracerLen = tpl.Size.Z
			end
		end

		for d = 0, activeCount - 1 do
			local slot = buffer.readu32(entityStore.denseActive, d * 4)
			local off8 = slot * 8
			local off4 = slot * 4
			local off2 = slot * 2

			local pFlags = buffer.readu16(entityStore.flags, off2)
			if bit32.band(pFlags, Types.FlagBits.VISIBLE) ~= 0 then
				local startTime = buffer.readf64(entityStore.t0, off8)
				local endTime = buffer.readf64(entityStore.tEnd, off8)
				if now >= startTime and now <= endTime then
					local x0 = buffer.readf64(entityStore.pos0X, off8)
					local y0 = buffer.readf64(entityStore.pos0Y, off8)
					local z0 = buffer.readf64(entityStore.pos0Z, off8)
					local vx0 = buffer.readf64(entityStore.vel0X, off8)
					local vy0 = buffer.readf64(entityStore.vel0Y, off8)
					local vz0 = buffer.readf64(entityStore.vel0Z, off8)
					local k = buffer.readf32(entityStore.drag, off4)
					local gx = buffer.readf32(entityStore.gravX, off4)
					local gy = buffer.readf32(entityStore.gravY, off4)
					local gz = buffer.readf32(entityStore.gravZ, off4)

					local elapsed = now - startTime
					local posNow = ClosedFormLTI.evalPos(x0, y0, z0, vx0, vy0, vz0, gx, gy, gz, k, elapsed)
					local px = posNow.x
					local py = posNow.y
					local pz = posNow.z

					local inView = true
					local tier: LodTier = "HOT"
					if cull then
						local dx = px - cpx
						local dy = py - cpy
						local dz = pz - cpz
						local dSq = dx * dx + dy * dy + dz * dz
						tier = classifyTier(dSq)
						if dSq > cullDistSq then
							inView = false
						elseif cullOffscreen then
							local fwd = dx * lx + dy * ly + dz * lz
							if
								fwd < -frustumPad
								or math.abs(dx * rx + dy * ry + dz * rz) > fwd * tanH + frustumPad
								or math.abs(dx * ux + dy * uy + dz * uz) > fwd * tanV + frustumPad
							then
								inView = false
							end
						end
					end

					if inView then
						local key = packKey(slot, buffer.readu32(entityStore.gen, off4))

						if beamMode then
							if not shouldUpdateTier(tier, slot, stamp) and tracerByKey[key] ~= nil then
								stampByKey[key] = stamp
								tierByKey[key] = tier
								drawn += 1
							else
								local velNow = ClosedFormLTI.evalVel(vx0, vy0, vz0, gx, gy, gz, k, elapsed)
								local dirX = velNow.x
								local dirY = velNow.y
								local dirZ = velNow.z
								local dLenSq = dirX * dirX + dirY * dirY + dirZ * dirZ
								local tracer = acquireTracer(key)
								stampByKey[key] = stamp
								tierByKey[key] = tier
								local headPos = Vector3.new(px, py, pz)
								local tailPos = headPos
								if dLenSq > 1e-12 then
									local len = if tier == "WARM" and warmMode == "Compact" then tracerLen * warmScale else tracerLen
									local scale = len / math.sqrt(dLenSq)
									tailPos = Vector3.new(px - dirX * scale, py - dirY * scale, pz - dirZ * scale)
								end
								tracer.head.WorldPosition = headPos
								tracer.tail.WorldPosition = tailPos
								if not tracer.on then
									tracer.on = true
									tracer.beam.Enabled = true
								end
								drawn += 1
							end
						elseif tier == "COLD" and coldMode == "Cull" then
							if typeof(renderer.partByKey[key]) ~= "nil" then
								renderer.releasePart(key)
							end
						elseif not shouldUpdateTier(tier, slot, stamp) and typeof(renderer.partByKey[key]) ~= "nil" then
							local existingPart: BasePart = renderer.partByKey[key]
							local prevTier: LodTier? = tierByKey[key]
							applyTierVisuals(existingPart, tier, prevTier)
							stampByKey[key] = stamp
							tierByKey[key] = tier
							drawn += 1
						else
							local part = renderer.acquirePart(key)
							if typeof(part) ~= "nil" then
								local prevTier: LodTier? = tierByKey[key]
								applyTierVisuals(part, tier, prevTier)
								stampByKey[key] = stamp
								tierByKey[key] = tier
								local cf: CFrame
								if tier == "COLD" then
									cf = CFrame.new(px, py, pz)
								else
									local velNow = ClosedFormLTI.evalVel(vx0, vy0, vz0, gx, gy, gz, k, elapsed)
									local dirX = velNow.x
									local dirY = velNow.y
									local dirZ = velNow.z
									local dLenSq = dirX * dirX + dirY * dirY + dirZ * dirZ
									if dLenSq > 1e-12 then
										cf = CFrame.lookAt(Vector3.new(px, py, pz), Vector3.new(px + dirX, py + dirY, pz + dirZ))
									else
										cf = CFrame.new(px, py, pz)
									end
								end
								batchCount += 1
								partsBatch[batchCount] = part
								cframesBatch[batchCount] = cf
								drawn += 1
								if batchCount >= chunkSize then
									flushBatch(batchCount)
									batchCount = 0
								end
							end
						end
					end
				end
			end
		end

		for key in pairs(renderer.partByKey) do
			if stampByKey[key] ~= stamp then
				renderer.releasePart(key)
			end
		end

		for key in pairs(tracerByKey) do
			if stampByKey[key] ~= stamp then
				renderer.releasePart(key)
			end
		end

		for part: BasePart in pairs(parkSet) do
			batchCount += 1
			partsBatch[batchCount] = part
			cframesBatch[batchCount] = parkCF
			if batchCount >= chunkSize then
				flushBatch(batchCount)
				batchCount = 0
			end
		end
		table.clear(parkSet)

		if batchCount > 0 then
			flushBatch(batchCount)
		end

		for part: BasePart in pairs(trailResetOnWake) do
			enableAndClearTrails(part)
		end
		table.clear(trailResetOnWake)

		return drawn
	end

	return renderer
end

return BulkRendererModule