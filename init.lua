--[[lit-meta
	name = "ccuser44/sbuff"
	version = "1.0.5"
	description = "Socket Buffer. Buffered schema like reader for sockets. Supports the Lua string.pack format"
	tags = { "buffer", "binary", "protocol", "socket" }
	license = "MIT"
	author = { name = "ccuser44", email = "68124053+ccuser44@users.noreply.github.com" }
	homepage = "https://github.com/ccuser44/sbuff"
	dependencies = { "Richy-Z/string-extensions" }
	files = { "**.lua", "!**spec.lua", "!test*", }
]]
local ffi = require("ffi")
local strext = require("string-extensions")

pcall(require, "table.new") -- LuaJIT support
pcall(require, "table.clear") -- LuaJIT support

local ENABLE_DEBUGGING = false
local CONN_TERM = "Connection terminated due to: "
local MAX_ERRORS = 64
local REGISTERED_HANDLERS = { "connect", "data", "end", "error", "close" }

local function assertCoroutine(status, err)
	if not status then
		error(CONN_TERM .. tostring(err), 2)
	else
		return status, err
	end
end

local function readBuffLen(buff, n)
	local trail = nil

	if buff.strlen < n then
		repeat
			assertCoroutine(coroutine.yield())
		until buff.strlen >= n
	elseif buff.strlen > n * 2 then
		local len = 0

		for i = buff.head, buff.trail do
			len = len + #buff[i]

			if len >= n then
				trail = i
				break
			end
		end
	end

	local raw, max, realTrail, head = table.concat(buff, buff.head, trail or buff.trail), buff.maxTrail, buff.trail, buff.head
	table.clear(buff)

	local result = raw:sub(1, n)
	buff.head, buff.trail, buff.maxTrail = trail and trail + 1 or 1, trail and realTrail or 1, max
	buff[buff.head] = raw:sub(n + 1)
	buff.strlen = #buff[buff.head]

	return result
end

local function readBuffLenMemCpy(buff, n, dest)
	while buff.strlen < n do
		assertCoroutine(coroutine.yield())
	end

	local lastI, remainder, len = buff.head, n, buff.trail

	for i = 1, len do
		local v = buff[i]

		if v ~= "" then
			if remainder < #v then
				if remainder > 0 then
					ffi.copy(dest + n - remainder, v, remainder)
				end

				lastI = i
				break
			else
				ffi.copy(dest + n - remainder, v, #v)
			end

			remainder = remainder - #v
		end

		buff[i] = nil
	end

	if buff[lastI] then
		buff[lastI] = string.sub(buff[lastI], remainder + 1)
		buff.head = lastI
	elseif lastI ~= len then
		buff.head = lastI + 1
	else
		buff.head, buff.trail = 1, 0
	end

	buff.strlen = buff.strlen - n
end

local function findNullStr(buff, last)
	for i = last + 1, buff.trail do
		local found = string.find(buff[i], "\0", 1, true)

		if found then
			for i2 = 1, i - 1 do
				found = found + #buff[i2]
			end

			return i, found
		end
	end

	return buff.trail, nil
end

local function readBuffStr(buff)
	local checkIdx, foundIdx = findNullStr(buff, buff.head - 1)

	while not foundIdx do
		assertCoroutine(coroutine.yield())
		checkIdx, foundIdx = findNullStr(buff, checkIdx)
	end

	return readBuffLen(buff, foundIdx)
end

local function writeSocket(self, schema, ...)
	assert(not self.destroyed and not self._destroyed, "Cannot write to a closed socket!")
	self:write(string.pack(schema, ...))
end

local function readSocket(self, schema, buff)
	assert(not self.destroyed and not self._destroyed, "Cannot write to a closed socket!")
	local schemas = string.split(schema, "s")
	local data = table.new(#schemas + #schema - #string.gsub(schema, "z", ""), 0)
	local endian = ""
	local totalLen = 0

	for idx, str in ipairs(schemas) do
		for i, v in ipairs(string.split(str, "z")) do
			if i > 2 then
				table.insert(data, readBuffStr(buff))
			end

			endian = string.match(v, ".*([<>=])") or endian
			local slen = i <= 1 and idx > 1 and endian .. (string.match(v, "^%s*(%d+)") and "I" .. string.match(v, "^%s*(%d+)") or "T")
			table.insert(data, readBuffLen(buff, string.packsize(slen and "c" .. tostring(string.unpack(readBuffLen(buff, string.packsize(slen)), slen)) .. string.gsub(v, "^%s*%d+", "") or v)))
		end
	end

	return string.unpack(schema, table.concat(data))
end

local function disconnectSocket(socket)
	for _, v in ipairs(REGISTERED_HANDLERS) do
		pcall(socket.removeListener, socket, v)
	end

	return socket
end

local function destroySocket(socket)
	disconnectSocket(socket)
	socket:destroy()
end

local function connectSocket(socket, buff)
	buff.strlen, buff.head, buff.trail, buff.maxTrail = buff.strlen or 0, buff.head or 1, buff.trail or 0, buff.maxTrail or 1
	local co, errors = assert(coroutine.running(), "No available co-routine to buffer packets"), 0

	socket:on("connect", function()
		if ENABLE_DEBUGGING then
			print("CONNECTED")
		end

		coroutine.resume(co, true)
		errors = 0
	end)

	socket:on("data", function(data)
		if ENABLE_DEBUGGING then
			print("received data:", string.format(string.rep("%02x", #data, " "), string.byte(data, 1, #data)), "len:", #data)
		end

		if not buff[1] and buff.trail + 1 > buff.maxTrail then
			table.move(buff, buff.head, buff.trail, 1)
			buff.maxTrail, buff.trail, buff.head = buff.trail + 1, buff.trail - buff.head, 1
		end

		buff.trail = buff.trail + 1
		buff[buff.trail], buff.strlen, errors = data, buff.strlen + #data, 0
		coroutine.resume(co, true)
	end)

	socket:once("end", function()
		if ENABLE_DEBUGGING then
			print("client disconnected")
		end

		coroutine.resume(co, false, "Connection ended")
		destroySocket(socket)
	end)

	socket:on("error", function(err)
		if ENABLE_DEBUGGING then
			print("socket error:", err)
		end

		errors = errors + 1

		if errors > MAX_ERRORS then -- Hande errors gracefully but if it's stuck then close
			coroutine.resume(co, false, err)
			destroySocket(socket)
		end
	end)

	socket:once("close", function()
		if ENABLE_DEBUGGING then
			print("CLOSE")
		end

		coroutine.resume(co, false, "Connection closed")
		destroySocket(socket)
	end)
end

return {
	writeSocket = writeSocket,
	readSocket = readSocket,
	readSocketLen = readBuffLen,
	readSocketLenMemCpy = readBuffLenMemCpy,
	readSocketStr = readBuffStr,
	connectSocket = connectSocket,
	disconnectSocket = disconnectSocket,
	assertCoroutine = assertCoroutine
}
