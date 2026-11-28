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

    Segment-to-sphere and segment-to-capsule closest-point and hit tests

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]

local SegmentMath = {}

local EPS_DENOM = 1e-12

local function clamp01(x: number): number
	if x < 0 then
		return 0
	end
	if x > 1 then
		return 1
	end
	return x
end

function SegmentMath.closestPointOnSegment(
	ax: number,
	ay: number,
	az: number,
	bx: number,
	by: number,
	bz: number,
	px: number,
	py: number,
	pz: number
): (number, number, number, number)
	local abx = bx - ax
	local aby = by - ay
	local abz = bz - az
	local lenSq = abx * abx + aby * aby + abz * abz
	if lenSq <= EPS_DENOM then
		return ax, ay, az, 0
	end
	local apx = px - ax
	local apy = py - ay
	local apz = pz - az
	local t = clamp01((apx * abx + apy * aby + apz * abz) / lenSq)
	return ax + abx * t, ay + aby * t, az + abz * t, t
end

function SegmentMath.segmentSphereHit(
	ax: number,
	ay: number,
	az: number,
	bx: number,
	by: number,
	bz: number,
	cx: number,
	cy: number,
	cz: number,
	combinedRadius: number
): (boolean, number, number, number, number, number)
	local qx, qy, qz, t = SegmentMath.closestPointOnSegment(ax, ay, az, bx, by, bz, cx, cy, cz)
	local dx = qx - cx
	local dy = qy - cy
	local dz = qz - cz
	local distSq = dx * dx + dy * dy + dz * dz
	local rSq = combinedRadius * combinedRadius
	if distSq > rSq then
		return false, 1, qx, qy, qz, distSq
	end
	return true, t, qx, qy, qz, distSq
end

function SegmentMath.segmentCapsuleHit(
	ax: number,
	ay: number,
	az: number,
	bx: number,
	by: number,
	bz: number,
	sx: number,
	sy: number,
	sz: number,
	ex: number,
	ey: number,
	ez: number,
	combinedRadius: number
): (boolean, number, number, number, number, number, number, number, number)
	local ux = bx - ax
	local uy = by - ay
	local uz = bz - az
	local vx = ex - sx
	local vy = ey - sy
	local vz = ez - sz
	local wx = ax - sx
	local wy = ay - sy
	local wz = az - sz

	local a = ux * ux + uy * uy + uz * uz
	local b = ux * vx + uy * vy + uz * vz
	local c = vx * vx + vy * vy + vz * vz
	local d = ux * wx + uy * wy + uz * wz
	local e = vx * wx + vy * wy + vz * wz

	local denom = a * c - b * b
	local sN: number
	local sD = denom
	local tN: number
	local tD = denom

	if denom <= EPS_DENOM then
		sN = 0
		sD = 1
		tN = e
		tD = c
	else
		sN = b * e - c * d
		tN = a * e - b * d
		if sN < 0 then
			sN = 0
			tN = e
			tD = c
		elseif sN > sD then
			sN = sD
			tN = e + b
			tD = c
		end
	end

	local sc: number
	if tN < 0 then
		tN = 0
		if -d < 0 then
			sc = 0
		elseif -d > a then
			sc = 1
		else
			sc = -d / a
		end
	elseif tN > tD then
		tN = tD
		if (-d + b) < 0 then
			sc = 0
		elseif (-d + b) > a then
			sc = 1
		else
			sc = (-d + b) / a
		end
	else
		sc = if sD <= EPS_DENOM then 0 else sN / sD
	end

	local tc: number
	if c <= EPS_DENOM then
		tc = 0
	else
		tc = clamp01((b * sc + e) / c)
	end

	sc = clamp01(sc)

	local p1x = ax + ux * sc
	local p1y = ay + uy * sc
	local p1z = az + uz * sc
	local p2x = sx + vx * tc
	local p2y = sy + vy * tc
	local p2z = sz + vz * tc
	local dx = p1x - p2x
	local dy = p1y - p2y
	local dz = p1z - p2z
	local distSq = dx * dx + dy * dy + dz * dz
	local rSq = combinedRadius * combinedRadius

	if distSq > rSq then
		return false, sc, p1x, p1y, p1z, p2x, p2y, p2z, distSq
	end

	return true, sc, p1x, p1y, p1z, p2x, p2y, p2z, distSq
end

return SegmentMath