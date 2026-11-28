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

    Fixed-point i32 (1/1024 stud) quantization and dequantization helpers
]]

local FixedPoint = {}

local SCALE = 1024
local INV_SCALE = 1 / 1024
local I32_MIN = -2147483648 -- -2^31
local I32_MAX = 2147483647 -- 2^31 - 1

local function roundHalfSymmetric(scaled: number): number
	local rounded = if scaled >= 0
		then math.floor(scaled + 0.5)
		else math.ceil(scaled - 0.5)
	return math.clamp(rounded, I32_MIN, I32_MAX)
end

function FixedPoint.quantizeVec3I32(v: vector): (number, number, number)
	return
		roundHalfSymmetric(v.x * SCALE),
		roundHalfSymmetric(v.y * SCALE),
		roundHalfSymmetric(v.z * SCALE)
end

function FixedPoint.dequantizeVec3F64(qx: number, qy: number, qz: number): vector
	return vector.create(qx * INV_SCALE, qy * INV_SCALE, qz * INV_SCALE)
end

return FixedPoint