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

    Chord length capping and sagitta step bounds

    Sagitta bound: a substep of length h on a path with acceleration bound A deviates from its chord by at most A * h^2 / 8,
    so splits = ceil(sqrt(A * dt^2 / (8 * sagittaEpsilon))) keeps every chord within sagittaEpsilon, unless maxSplits caps it.
    The README section Error bound adds the f32 vector and WireCodec rounding terms to this one.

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

local CurvatureBound = {}

function CurvatureBound.sagittaMax(accelBound: number, dt: number): number
	local boundedAccel = if accelBound > 0 then accelBound else 0
	return 0.125 * boundedAccel * dt * dt
end

function CurvatureBound.computeSplits(
	accelBound: number,
	dt: number,
	sagittaEpsilon: number,
	maxSplits: number
): number
	if sagittaEpsilon <= 0 or maxSplits <= 1 or dt <= 0 then
		return 1
	end
	local sMax = CurvatureBound.sagittaMax(accelBound, dt)
	if sMax <= sagittaEpsilon then
		return 1
	end
	local splits = math.ceil(math.sqrt(sMax / sagittaEpsilon))
	if splits < 1 then
		return 1
	end
	if splits > maxSplits then
		return maxSplits
	end
	return splits
end

function CurvatureBound.chordSplits(
	ax: number,
	ay: number,
	az: number,
	bx: number,
	by: number,
	bz: number,
	maxChordLength: number,
	maxSplits: number
): number
	if maxChordLength <= 0 or maxSplits <= 1 then
		return 1
	end
	local dx = bx - ax
	local dy = by - ay
	local dz = bz - az
	local distSq = dx * dx + dy * dy + dz * dz
	local maxSq = maxChordLength * maxChordLength
	if distSq <= maxSq then
		return 1
	end
	local splits = math.ceil(math.sqrt(distSq / maxSq))
	if splits < 1 then
		return 1
	end
	if splits > maxSplits then
		return maxSplits
	end
	return splits
end

return CurvatureBound