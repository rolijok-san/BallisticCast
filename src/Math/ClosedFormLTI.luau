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

    Analytical drag and gravity solver (v5.1) with phi1 and series-remainder regime cutoffs
]]

local ClosedFormLTI = {}

local KT_SERIES = 0.04

local function phi1(u: number): number
	return 1 + u * (-1 / 2 + u * (1 / 6 + u * (-1 / 24 + u * (1 / 120 + u * (-1 / 720 + u * (1 / 5040 + u * (-1 / 40320)))))))
end

local function psi(u: number): number
	return 1 / 2 + u * (-1 / 6 + u * (1 / 24 + u * (-1 / 120 + u * (1 / 720 + u * (-1 / 5040 + u * (1 / 40320 + u * (-1 / 362880)))))))
end

local function evalPosAxis(
	p0: number,
	v0: number,
	g: number,
	k: number,
	t: number
): number
	if t <= 0 then
		return p0
	end

	local effK = if k > 0 then k else 0
	local kt = effK * t

	if kt < KT_SERIES then
		local a0 = g - effK * v0
		return p0 + v0 * t + a0 * t * t * psi(kt)
	end

	local invK = 1 / effK
	local gOverK = g * invK
	return p0 + (v0 - gOverK) * ((1 - math.exp(-kt)) * invK) + gOverK * t
end

local function evalVelAxis(
	v0: number,
	g: number,
	k: number,
	t: number
): number
	if t <= 0 then
		return v0
	end

	local effK = if k > 0 then k else 0
	local kt = effK * t

	if kt < KT_SERIES then
		return v0 + (g - effK * v0) * t * phi1(kt)
	end

	local vTerm = g / effK
	return vTerm + (v0 - vTerm) * math.exp(-kt)
end

function ClosedFormLTI.evalPos(
	x0: number,
	y0: number,
	z0: number,
	vx0: number,
	vy0: number,
	vz0: number,
	gx: number,
	gy: number,
	gz: number,
	k: number,
	t: number
): vector
	if t > 0 and k > 0 and (k * t) >= KT_SERIES then
		local invK = 1 / k
		local f = (1 - math.exp(-(k * t))) * invK
		local gxk = gx * invK
		local gyk = gy * invK
		local gzk = gz * invK
		return vector.create(
			x0 + (vx0 - gxk) * f + gxk * t,
			y0 + (vy0 - gyk) * f + gyk * t,
			z0 + (vz0 - gzk) * f + gzk * t
		)
	end
	return vector.create(
		evalPosAxis(x0, vx0, gx, k, t),
		evalPosAxis(y0, vy0, gy, k, t),
		evalPosAxis(z0, vz0, gz, k, t)
	)
end

function ClosedFormLTI.evalVel(
	vx0: number,
	vy0: number,
	vz0: number,
	gx: number,
	gy: number,
	gz: number,
	k: number,
	t: number
): vector
	if t > 0 and k > 0 and (k * t) >= KT_SERIES then
		local invK = 1 / k
		local e = math.exp(-(k * t))
		local tx = gx * invK
		local ty = gy * invK
		local tz = gz * invK
		return vector.create(tx + (vx0 - tx) * e, ty + (vy0 - ty) * e, tz + (vz0 - tz) * e)
	end
	return vector.create(
		evalVelAxis(vx0, gx, k, t),
		evalVelAxis(vy0, gy, k, t),
		evalVelAxis(vz0, gz, k, t)
	)
end

return ClosedFormLTI
