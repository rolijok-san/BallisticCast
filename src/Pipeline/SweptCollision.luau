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

    HitboxPass, clamped WorldPass, earliest-hit ordering, and pierce/ricochet DAG re-entry, where each pierce spends a per-material or per-tag cost from Core.PierceTable against pierceCap

    Re-entry advances time by the time needed to travel the same clamped step it advances in space along the chord, so
    tHit stays on the trajectory through any number of pierces. Earliest-hit ordering is strict on tHit and distanceSq is
    the squared path distance from the span origin to the hit. Ricochet results carry no velocity: the Stepper reflects
    the integrator velocity at tHit.
]]

local Types = require(script.Parent.Parent.Types)
local HitboxGridModule = require(script.Parent.Parent.Core.HitboxGrid)
local WorldGridModule = require(script.Parent.Parent.Core.WorldGrid)
local PierceTable = require(script.Parent.Parent.Core.PierceTable)

export type CastShape = Types.CastShape

export type SegmentSpan = {
	ax: number,
	ay: number,
	az: number,
	bx: number,
	by: number,
	bz: number,
	tStart: number,
	tEnd: number,
	projRadius: number,
	castShape: CastShape?,
	castSize: vector?,
	ignoreTargetId: number,
	hasDynamicWorld: boolean,
}

export type CollisionStepResult = {
	hit: Types.HitCandidate?,
	continueSpan: SegmentSpan?,
	newVelX: number?,
	newVelY: number?,
	newVelZ: number?,
	newPosX: number?,
	newPosY: number?,
	newPosZ: number?,
	consumePiercing: boolean,
	consumeRicochet: boolean,
	pierceCost: number,
}

export type RaycastHook = (
	origin: vector,
	direction: vector,
	filter: { Instance },
	castShape: CastShape?,
	castSize: vector?,
	radius: number?
) -> RaycastResult?

export type SweptCollision = {
	evaluateSpan: (
		span: SegmentSpan,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		dt: number,
		flags: number,
		pierceRemaining: number,
		ricochetRemaining: number,
		reentryEpsilon: number,
		raycastFn: RaycastHook?
	) -> CollisionStepResult,
}

local SweptCollisionModule = {}

local EMPTY_FILTER: { Instance } = {}

-- Studs of wall per pierce-cost multiple.
-- 0 = per-surface pricing (a 1-stud and a 100-stud wall cost the same single pierce).
-- > 0 = cost becomes ceil(tableCost * max(1, thickness / THICKNESS_UNIT)) and re-entry resumes just past the exit face.
local THICKNESS_UNIT = 0

local backParams = RaycastParams.new()
backParams.FilterType = Enum.RaycastFilterType.Include

-- Chord length through `inst` from the hit point toward the span end: one reverse cast from the far end, filtered to that part.
-- No back hit means the part extends past the span end, so the whole remaining chord counts.
local function wallThickness(
	inst: Instance,
	hx: number,
	hy: number,
	hz: number,
	dirX: number,
	dirY: number,
	dirZ: number,
	remain: number
): number
	backParams.FilterDescendantsInstances = { inst }
	local back = workspace:Raycast(
		Vector3.new(hx + dirX * remain, hy + dirY * remain, hz + dirZ * remain),
		Vector3.new(-dirX * remain, -dirY * remain, -dirZ * remain),
		backParams
	)
	if back == nil then
		return remain
	end
	local p = back.Position
	local ex, ey, ez = p.X - hx, p.Y - hy, p.Z - hz
	return math.sqrt(ex * ex + ey * ey + ez * ez)
end

local function resolveCastShape(shape: CastShape?, radius: number, castSize: vector?): CastShape
	if shape == "Blockcast" and castSize ~= nil then
		return "Blockcast"
	end
	if shape == "Raycast" then
		return "Raycast"
	end
	if shape == "Spherecast" then
		return "Spherecast"
	end
	return if radius > 0 then "Spherecast" else "Raycast"
end

local function computeEffectiveRadius(shape: CastShape, radius: number, castSize: vector?): number
	if shape == "Raycast" then
		return 0
	end
	if shape == "Blockcast" and castSize ~= nil then
		local halfMax = 0.5 * math.max(math.abs(castSize.x), math.abs(castSize.y), math.abs(castSize.z))
		return if halfMax > 0 then halfMax else math.max(0, radius)
	end
	if shape == "Spherecast" and castSize ~= nil and castSize.x > 0 then
		return 0.5 * castSize.x
	end
	return math.max(0, radius)
end

function SweptCollisionModule.effectiveRadius(shape: CastShape?, radius: number, castSize: vector?): number
	return computeEffectiveRadius(resolveCastShape(shape, radius, castSize), radius, castSize)
end

local sharedCastParams = RaycastParams.new()
sharedCastParams.FilterType = Enum.RaycastFilterType.Exclude

local function defaultCast(
	origin: vector,
	direction: vector,
	shape: CastShape,
	radius: number,
	castSize: vector?,
	filter: { Instance },
	include: boolean
): RaycastResult?
	sharedCastParams.FilterType = if include then Enum.RaycastFilterType.Include else Enum.RaycastFilterType.Exclude
	sharedCastParams.FilterDescendantsInstances = filter
	local pos = Vector3.new(origin.x, origin.y, origin.z)
	local dir = Vector3.new(direction.x, direction.y, direction.z)
	if shape == "Blockcast" and castSize ~= nil then
		local bx = math.max(1e-3, math.abs(castSize.x))
		local by = math.max(1e-3, math.abs(castSize.y))
		local bz = math.max(1e-3, math.abs(castSize.z))
		local lookAt = if dir.Magnitude > 1e-6 then CFrame.lookAt(pos, pos + dir) else CFrame.new(pos)
		return workspace:Blockcast(lookAt, Vector3.new(bx, by, bz), dir, sharedCastParams)
	elseif shape == "Spherecast" and radius > 0 then
		return workspace:Spherecast(pos, radius, dir, sharedCastParams)
	end
	return workspace:Raycast(pos, dir, sharedCastParams)
end

local function sweptSphereEntry(
	ax: number,
	ay: number,
	az: number,
	bx: number,
	by: number,
	bz: number,
	cx0: number,
	cy0: number,
	cz0: number,
	tvx: number,
	tvy: number,
	tvz: number,
	spanDur: number,
	radius: number
): (boolean, number, number, number, number)
	local ox = ax - cx0
	local oy = ay - cy0
	local oz = az - cz0
	local rSq = radius * radius
	local cVal = ox * ox + oy * oy + oz * oz - rSq

	if cVal <= 0 then
		return true, 0, ax, ay, az
	end

	local dxRel = (bx - ax) - tvx * spanDur
	local dyRel = (by - ay) - tvy * spanDur
	local dzRel = (bz - az) - tvz * spanDur

	local aQuad = dxRel * dxRel + dyRel * dyRel + dzRel * dzRel
	if aQuad <= 1e-12 then
		return false, 2, bx, by, bz, math.huge
	end

	local bQuad = ox * dxRel + oy * dyRel + oz * dzRel
	if bQuad >= 0 then
		return false, 2, bx, by, bz, math.huge
	end

	local disc = bQuad * bQuad - aQuad * cVal
	if disc < 0 then
		return false, 2, bx, by, bz, math.huge
	end

	local tau = (-bQuad - math.sqrt(disc)) / aQuad
	if tau < 0 or tau > 1 then
		return false, 2, bx, by, bz, math.huge
	end

	local px = ax + (bx - ax) * tau
	local py = ay + (by - ay) * tau
	local pz = az + (bz - az) * tau
	return true, tau, px, py, pz
end

local function rayEntryTime(
	ox: number,
	oy: number,
	oz: number,
	dx: number,
	dy: number,
	dz: number,
	radius: number
): number
	local c = ox * ox + oy * oy + oz * oz - radius * radius
	if c <= 0 then
		return 0
	end
	local a = dx * dx + dy * dy + dz * dz
	if a <= 1e-12 then
		return 2
	end
	local b = ox * dx + oy * dy + oz * dz
	if b >= 0 then
		return 2
	end
	local disc = b * b - a * c
	if disc < 0 then
		return 2
	end
	local t = (-b - math.sqrt(disc)) / a
	if t < 0 or t > 1 then
		return 2
	end
	return t
end

local function sweptCapsuleEntry(
	ax: number,
	ay: number,
	az: number,
	bx: number,
	by: number,
	bz: number,
	sx0: number,
	sy0: number,
	sz0: number,
	ex0: number,
	ey0: number,
	ez0: number,
	tvx: number,
	tvy: number,
	tvz: number,
	spanDur: number,
	radius: number
): (boolean, number, number, number, number, number, number, number)
	local rSq = radius * radius
	local dxRel = (bx - ax) - tvx * spanDur
	local dyRel = (by - ay) - tvy * spanDur
	local dzRel = (bz - az) - tvz * spanDur

	local ox = ax - sx0
	local oy = ay - sy0
	local oz = az - sz0
	local axx = ex0 - sx0
	local ayy = ey0 - sy0
	local azz = ez0 - sz0
	local aaSq = axx * axx + ayy * ayy + azz * azz
	local hasAxis = aaSq > 1e-12

	local tau = rayEntryTime(ox, oy, oz, dxRel, dyRel, dzRel, radius)

	if hasAxis then
		local tEndCap = rayEntryTime(ox - axx, oy - ayy, oz - azz, dxRel, dyRel, dzRel, radius)
		if tEndCap < tau then
			tau = tEndCap
		end

		if tau > 0 then
			local invAA = 1 / aaSq
			local oa = (ox * axx + oy * ayy + oz * azz) * invAA
			local da = (dxRel * axx + dyRel * ayy + dzRel * azz) * invAA
			local opx = ox - axx * oa
			local opy = oy - ayy * oa
			local opz = oz - azz * oa
			local dpx = dxRel - axx * da
			local dpy = dyRel - ayy * da
			local dpz = dzRel - azz * da
			local cQ = opx * opx + opy * opy + opz * opz - rSq

			if cQ <= 0 and oa >= 0 and oa <= 1 then
				tau = 0
			else
				local aQ = dpx * dpx + dpy * dpy + dpz * dpz
				local bQ = opx * dpx + opy * dpy + opz * dpz
				if aQ > 1e-12 and bQ < 0 then
					local disc = bQ * bQ - aQ * cQ
					if disc >= 0 then
						local tc = (-bQ - math.sqrt(disc)) / aQ
						if tc >= 0 and tc <= 1 and tc < tau then
							local u = oa + da * tc
							if u >= 0 and u <= 1 then
								tau = tc
							end
						end
					end
				end
			end
		end
	end

	if tau > 1 then
		return false, 2, bx, by, bz, sx0, sy0, sz0
	end

	local px = ax + (bx - ax) * tau
	local py = ay + (by - ay) * tau
	local pz = az + (bz - az) * tau

	local rx = ox + dxRel * tau
	local ry = oy + dyRel * tau
	local rz = oz + dzRel * tau
	local u = 0
	if hasAxis then
		u = (rx * axx + ry * ayy + rz * azz) / aaSq
		if u < 0 then
			u = 0
		elseif u > 1 then
			u = 1
		end
	end
	local cx = axx * u
	local cy = ayy * u
	local cz = azz * u
	local shift = tau * spanDur
	return true, tau, px, py, pz, sx0 + cx + tvx * shift, sy0 + cy + tvy * shift, sz0 + cz + tvz * shift
end

function SweptCollisionModule.new(): SweptCollision
	local candidateScratch: { Types.HitboxRecord } = {}
	local spanScratchA: SegmentSpan = {
		ax = 0,
		ay = 0,
		az = 0,
		bx = 0,
		by = 0,
		bz = 0,
		tStart = 0,
		tEnd = 0,
		projRadius = 0,
		castShape = nil,
		castSize = nil,
		ignoreTargetId = 0,
		hasDynamicWorld = false,
	}
	local spanScratchB: SegmentSpan = {
		ax = 0,
		ay = 0,
		az = 0,
		bx = 0,
		by = 0,
		bz = 0,
		tStart = 0,
		tEnd = 0,
		projRadius = 0,
		castShape = nil,
		castSize = nil,
		ignoreTargetId = 0,
		hasDynamicWorld = false,
	}

	local self: SweptCollision = {
		evaluateSpan = nil :: any,
	}

	self.evaluateSpan = function(
		span: SegmentSpan,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		_dt: number,
		flags: number,
		pierceRemaining: number,
		ricochetRemaining: number,
		reentryEpsilon: number,
		raycastFn: RaycastHook?
	): CollisionStepResult
		local ax = span.ax
		local ay = span.ay
		local az = span.az
		local bx = span.bx
		local by = span.by
		local bz = span.bz
		local spanDuration = span.tEnd - span.tStart
		local safeDur = if spanDuration > 1e-9 then spanDuration else 1e-9
		local eps = if reentryEpsilon > 0 then reentryEpsilon else 1e-4

		local resolvedShape: CastShape = (resolveCastShape(span.castShape, span.projRadius, span.castSize) :: any) :: CastShape
		local effShapeRadius = computeEffectiveRadius(resolvedShape, span.projRadius, span.castSize)

		local dx = bx - ax
		local dy = by - ay
		local dz = bz - az
		local segLenSq = dx * dx + dy * dy + dz * dz
		local segLen = math.sqrt(segLenSq)
		local invSegLen = if segLen > 1e-6 then 1 / segLen else 0
		local dirX = dx * invSegLen
		local dirY = dy * invSegLen
		local dirZ = dz * invSegLen

		local bestT = 2
		local bestKind: Types.HitKind? = nil
		local bestTargetId = 0
		local bestInstance: Instance? = nil
		local bestMaterial: Enum.Material? = nil
		local bestPosX = bx
		local bestPosY = by
		local bestPosZ = bz
		local bestNormX = 0
		local bestNormY = 1
		local bestNormZ = 0

		local candCount = hitboxGrid.querySegment(
			ax,
			ay,
			az,
			bx,
			by,
			bz,
			effShapeRadius,
			candidateScratch
		)

		for i = 1, candCount do
			local rec = candidateScratch[i]
			local effRadius = rec.radius + effShapeRadius
			local tv = rec.velocity
			local tvx = tv.x
			local tvy = tv.y
			local tvz = tv.z

			if rec.kind == "Sphere" then
				local hitOk, tHit, qx, qy, qz = sweptSphereEntry(
					ax,
					ay,
					az,
					bx,
					by,
					bz,
					rec.center.x,
					rec.center.y,
					rec.center.z,
					tvx,
					tvy,
					tvz,
					spanDuration,
					effRadius
				)
				if hitOk and (tHit > 0 or rec.id ~= span.ignoreTargetId) and tHit < bestT then
					local cHitX = rec.center.x + tvx * (tHit * spanDuration)
					local cHitY = rec.center.y + tvy * (tHit * spanDuration)
					local cHitZ = rec.center.z + tvz * (tHit * spanDuration)
					local nx = qx - cHitX
					local ny = qy - cHitY
					local nz = qz - cHitZ
					local nLen = math.sqrt(nx * nx + ny * ny + nz * nz)
					if nLen > 1e-6 then
						local invN = 1 / nLen
						nx *= invN
						ny *= invN
						nz *= invN
					else
						nx = -dirX
						ny = -dirY
						nz = -dirZ
					end

					bestT = tHit
					bestKind = "Hitbox"
					bestTargetId = rec.id
					bestInstance = nil
					bestMaterial = nil
					bestPosX = qx
					bestPosY = qy
					bestPosZ = qz
					bestNormX = nx
					bestNormY = ny
					bestNormZ = nz
				end
			else
				local hitOk, tHit, px, py, pz, qx, qy, qz = sweptCapsuleEntry(
					ax,
					ay,
					az,
					bx,
					by,
					bz,
					rec.center.x,
					rec.center.y,
					rec.center.z,
					rec.axisEnd.x,
					rec.axisEnd.y,
					rec.axisEnd.z,
					tvx,
					tvy,
					tvz,
					spanDuration,
					effRadius
				)
				if hitOk and (tHit > 0 or rec.id ~= span.ignoreTargetId) and tHit < bestT then
					local nx = px - qx
					local ny = py - qy
					local nz = pz - qz
					local nLen = math.sqrt(nx * nx + ny * ny + nz * nz)
					if nLen > 1e-6 then
						local invN = 1 / nLen
						nx *= invN
						ny *= invN
						nz *= invN
					else
						nx = -dirX
						ny = -dirY
						nz = -dirZ
					end

					bestT = tHit
					bestKind = "Hitbox"
					bestTargetId = rec.id
					bestInstance = nil
					bestMaterial = nil
					bestPosX = px
					bestPosY = py
					bestPosZ = pz
					bestNormX = nx
					bestNormY = ny
					bestNormZ = nz
				end
			end
		end

		local maxRayFraction = if bestKind ~= nil then bestT else 1
		if maxRayFraction < 0 then
			maxRayFraction = 0
		elseif maxRayFraction > 1 then
			maxRayFraction = 1
		end

		local rayEndX = ax + dx * maxRayFraction
		local rayEndY = ay + dy * maxRayFraction
		local rayEndZ = az + dz * maxRayFraction
		local rayDirX = rayEndX - ax
		local rayDirY = rayEndY - ay
		local rayDirZ = rayEndZ - az
		local rayLen = math.sqrt(rayDirX * rayDirX + rayDirY * rayDirY + rayDirZ * rayDirZ)

		-- Contract: the static pass trusts worldGrid. A static part moved or added after the bake is invisible here
		-- until the grid is re-marked (clearStatic + markStaticPart).
		local staticOccupied = worldGrid.isStaticOccupiedSegment(
			ax,
			ay,
			az,
			rayEndX,
			rayEndY,
			rayEndZ,
			effShapeRadius
		)

		local shouldRayStatic = staticOccupied and rayLen > 1e-6
		local shouldRayDynamic = (span.hasDynamicWorld or bit32.band(flags, Types.FlagBits.DYNAMIC_WORLD) ~= 0) and rayLen > 1e-6

		if shouldRayStatic or shouldRayDynamic then
			local originVec = vector.create(ax, ay, az)
			local dirVec = vector.create(rayDirX, rayDirY, rayDirZ)
			local dynamicFilter = worldGrid.getDynamicExclude()
			local staticResult: RaycastResult? = nil
			if shouldRayStatic then
				staticResult = if raycastFn ~= nil
					then raycastFn(originVec, dirVec, dynamicFilter, resolvedShape, span.castSize, effShapeRadius)
					else defaultCast(originVec, dirVec, resolvedShape, effShapeRadius, span.castSize, dynamicFilter, false)
			end
			local dynamicResult: RaycastResult? = nil
			if shouldRayDynamic and #dynamicFilter > 0 then
				if raycastFn ~= nil then
					dynamicResult = raycastFn(originVec, dirVec, EMPTY_FILTER, resolvedShape, span.castSize, effShapeRadius)
					if dynamicResult ~= nil and not worldGrid.isDynamicInstance(dynamicResult.Instance) then
						dynamicResult = nil
					end
				else
					dynamicResult = defaultCast(originVec, dirVec, resolvedShape, effShapeRadius, span.castSize, dynamicFilter, true)
				end
			end
			local result: RaycastResult? = staticResult
			local resultIsDynamic = false
			if dynamicResult ~= nil then
				if staticResult == nil
					or (dynamicResult.Position - Vector3.new(ax, ay, az)).Magnitude < (staticResult.Position - Vector3.new(ax, ay, az)).Magnitude
				then
					result = dynamicResult
					resultIsDynamic = true
				end
			end

			if result ~= nil then
				local hitPos = result.Position
				local hdx = hitPos.X - ax
				local hdy = hitPos.Y - ay
				local hdz = hitPos.Z - az
				local hitDist = math.sqrt(hdx * hdx + hdy * hdy + hdz * hdz)
				local tWorld = if segLen > 1e-6 then hitDist / segLen else 0

				if tWorld < bestT then
					local norm = result.Normal
					local worldKind: Types.HitKind = if resultIsDynamic then "DynamicWorld" else "StaticWorld"
					bestT = tWorld
					bestKind = worldKind
					bestTargetId = 0
					bestInstance = result.Instance
					bestMaterial = result.Material
					bestPosX = hitPos.X
					bestPosY = hitPos.Y
					bestPosZ = hitPos.Z
					bestNormX = norm.X
					bestNormY = norm.Y
					bestNormZ = norm.Z
				end
			end
		end

		local resolvedKind: Types.HitKind? = bestKind
		if resolvedKind == nil then
			return {
				hit = nil,
				continueSpan = nil,
				newVelX = nil,
				newVelY = nil,
				newVelZ = nil,
				newPosX = nil,
				newPosY = nil,
				newPosZ = nil,
				consumePiercing = false,
				consumeRicochet = false,
				pierceCost = 1,
			}
		end

		local finalKind: Types.HitKind = resolvedKind
		local clampedT = if bestT < 0 then 0 elseif bestT > 1 then 1 else bestT
		local hitTime = span.tStart + spanDuration * clampedT

		local hitCandidate: Types.HitCandidate = {
			tHit = hitTime,
			distanceSq = clampedT * clampedT * segLenSq,
			hitKind = finalKind,
			targetId = bestTargetId,
			position = vector.create(bestPosX, bestPosY, bestPosZ),
			normal = vector.create(bestNormX, bestNormY, bestNormZ),
		}

		local pierceCost = 1
		local canPierce = false
		local wallSkip = 0
		if bit32.band(flags, Types.FlagBits.PIERCING) ~= 0 then
			pierceCost = PierceTable.cost(finalKind, bestTargetId, bestInstance, bestMaterial)
			if THICKNESS_UNIT > 0 and bestInstance ~= nil and pierceCost > 0 and pierceCost <= pierceRemaining and segLen > 1e-6 then
				local remain = segLen * (1 - clampedT)
				if remain > 1e-6 then
					wallSkip = wallThickness(bestInstance, bestPosX, bestPosY, bestPosZ, dirX, dirY, dirZ, remain)
					local scale = wallSkip / THICKNESS_UNIT
					if scale > 1 then
						pierceCost = math.ceil(pierceCost * scale)
					end
				end
			end
			if pierceRemaining >= pierceCost then
				canPierce = true
			end
		end

		local canRicochet = bit32.band(flags, Types.FlagBits.RICOCHET) ~= 0 and ricochetRemaining > 0

		if not canPierce and not canRicochet then
			return {
				hit = hitCandidate,
				continueSpan = nil,
				newVelX = nil,
				newVelY = nil,
				newVelZ = nil,
				newPosX = nil,
				newPosY = nil,
				newPosZ = nil,
				consumePiercing = false,
				consumeRicochet = false,
				pierceCost = 1,
			}
		end

		local remainLen = segLen * (1 - clampedT)
		local pierceStep = if segLen <= 1e-6 then 0
			elseif canPierce and wallSkip > 0 then math.min(wallSkip + eps, remainLen)
			else math.min(eps, remainLen * 0.5)
		local dtAdvance = if segLen > 1e-6 then pierceStep * safeDur * invSegLen else math.min(1e-6, spanDuration * 0.5)
		local nextTime = if clampedT >= 1 or (segLen > 1e-6 and pierceStep >= remainLen) then span.tEnd else math.min(hitTime + dtAdvance, span.tEnd)

		local outPx: number? = nil
		local outPy: number? = nil
		local outPz: number? = nil

		if canRicochet and not canPierce then
			outPx = bestPosX + bestNormX * eps
			outPy = bestPosY + bestNormY * eps
			outPz = bestPosZ + bestNormZ * eps
		end

		if nextTime >= span.tEnd then
			return {
				hit = hitCandidate,
				continueSpan = nil,
				newVelX = nil,
				newVelY = nil,
				newVelZ = nil,
				newPosX = outPx,
				newPosY = outPy,
				newPosZ = outPz,
				consumePiercing = canPierce,
				consumeRicochet = not canPierce and canRicochet,
				pierceCost = pierceCost,
			}
		end

		local nextSpan: SegmentSpan = if span == spanScratchA then spanScratchB else spanScratchA
		nextSpan.tStart = nextTime
		nextSpan.tEnd = span.tEnd
		nextSpan.projRadius = span.projRadius
		nextSpan.castShape = span.castShape
		nextSpan.castSize = span.castSize
		nextSpan.ignoreTargetId = if finalKind == "Hitbox" then bestTargetId else 0
		nextSpan.hasDynamicWorld = span.hasDynamicWorld

		if canRicochet and not canPierce then
			local axNext = bestPosX + bestNormX * eps
			local ayNext = bestPosY + bestNormY * eps
			local azNext = bestPosZ + bestNormZ * eps

			nextSpan.ax = axNext
			nextSpan.ay = ayNext
			nextSpan.az = azNext
			nextSpan.bx = axNext
			nextSpan.by = ayNext
			nextSpan.bz = azNext

			return {
				hit = hitCandidate,
				continueSpan = nextSpan,
				newVelX = nil,
				newVelY = nil,
				newVelZ = nil,
				newPosX = axNext,
				newPosY = ayNext,
				newPosZ = azNext,
				consumePiercing = false,
				consumeRicochet = true,
				pierceCost = pierceCost,
			}
		end

		local startX = bestPosX + dirX * pierceStep
		local startY = bestPosY + dirY * pierceStep
		local startZ = bestPosZ + dirZ * pierceStep
		nextSpan.ax = startX
		nextSpan.ay = startY
		nextSpan.az = startZ
		nextSpan.bx = bx
		nextSpan.by = by
		nextSpan.bz = bz

		return {
			hit = hitCandidate,
			continueSpan = nextSpan,
			newVelX = nil,
			newVelY = nil,
			newVelZ = nil,
			newPosX = startX,
			newPosY = startY,
			newPosZ = startZ,
			consumePiercing = true,
			consumeRicochet = false,
			pierceCost = pierceCost,
		}
	end

	return self
end

return SweptCollisionModule