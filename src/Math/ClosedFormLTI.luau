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

-- Exact IEEE-754 binary64 machine epsilon: 2^-52 via ldexp.
local EPS_MACH = math.ldexp(1, -52)

--[[
Reminder bounds for cubic Taylor series on u = k * t > 0:

exp(-u)  approx 1 - u + u^2/2 - u^3/6      => |R_3| <= u^4 / 24  <= EPS_MACH  => u <= (24 * EPS_MACH)^(1/4)
phi1(u)  approx 1 - u/2 + u^2/6 - u^3/24   => |R_3| <= u^4 / 120 <= EPS_MACH  => u <= (120 * EPS_MACH)^(1/4)

Note: These bound the series truncation remainder on the dimensionless argument u,
not end-to-end relative ULP accuracy of the full position/velocity sum when scaled by large terms.
]]-- 
local KT_EXP_THRESHOLD = (24 * EPS_MACH) ^ 0.25
local KT_PHI1_THRESHOLD = (120 * EPS_MACH) ^ 0.25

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
	-- Under bounded elapsed time t, effK <= EPS_MACH keeps effK * t negligible so drag is omitted.
	if effK <= EPS_MACH then
		local a0 = g - effK * v0
		local t2 = t * t
		local t3 = t2 * t
		local t4 = t3 * t
		return p0
			+ v0 * t
			+ 0.5 * a0 * t2
		- (effK / 6) * a0 * t3
			+ ((effK * effK) / 24) * a0 * t4
	end

	local kt = effK * t
	local invK = 1 / effK
	local gOverK = g * invK
	local vDiff = v0 - gOverK

	if kt < KT_PHI1_THRESHOLD then
		local u = kt
		local u2 = u * u
		local u3 = u2 * u
		local phi1 = 1 - 0.5 * u + (u2 / 6) - (u3 / 24)
		return p0 + vDiff * (t * phi1) + gOverK * t
	end

	local oneMinusExp = 1 - math.exp(-kt)
	return p0 + vDiff * (oneMinusExp * invK) + gOverK * t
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
	if effK <= EPS_MACH then
		local a0 = g - effK * v0
		local t2 = t * t
		local t3 = t2 * t
		return v0
			+ a0 * t
		- 0.5 * effK * a0 * t2
			+ ((effK * effK) / 6) * a0 * t3
	end

	local kt = effK * t
	local vTerm = g / effK
	local vDiff = v0 - vTerm

	if kt < KT_EXP_THRESHOLD then
		local u = kt
		local u2 = u * u
		local u3 = u2 * u
		local expNeg = 1 - u + 0.5 * u2 - (u3 / 6)
		return vTerm + vDiff * expNeg
	end

	return vTerm + vDiff * math.exp(-kt)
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
	if t > 0 and k > EPS_MACH and (k * t) >= KT_PHI1_THRESHOLD then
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
	if t > 0 and k > EPS_MACH and (k * t) >= KT_EXP_THRESHOLD then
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