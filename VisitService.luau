local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local DataStoreService = game:GetService("DataStoreService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local VisitConfig = require(ReplicatedStorage.Shared.Config.VisitConfig)
local Visit = require(ServerScriptService.Classes.Visit)

local VisitService = {}
VisitService.__index = VisitService

local TEST = RunService:IsStudio() and "test/" or "" -- a playtest never mixes with real players
local FRESH = 20 -- seconds an answer is kept before the data store is asked again

function VisitService.new(services)
	local self = setmetatable({ Services = services, Visits = {}, Queue = {}, Sums = {}, Cache = {} }, VisitService)
	local ok, store = pcall(function() return DataStoreService:GetDataStore("Visits") end)
	self.Store = ok and game.PlaceId ~= 0 and store or nil
	return self
end

local function dayOf(time) return math.floor(time / 86400) end
local function sumKey(day) return TEST .. "sum/" .. day end
local function hourKey(day, hour) return TEST .. "visits/" .. day .. "/" .. hour end

-- made by whoever asks first: the services start in any order
function VisitService:Get(player)
	if VisitConfig.On and not self.Visits[player] and player.Parent then self.Visits[player] = Visit.new(player) end
	return self.Visits[player]
end

local function bump(list, key, by) list[key] = (list[key] or 0) + (by or 1) end

-- adds one visit to the totals of its day
local function count(sum, row)
	bump(sum, "Visits")
	bump(sum, "Time", row.Long)
	if row.Long >= 300 then bump(sum, "Five") end
	for _, name in ipairs({ "Far", "Place", "Signs", "Length", "StepSum", "StepCount", "Device" }) do sum[name] = sum[name] or {} end
	bump(sum.Far, "s" .. row.Far)
	bump(sum.Place, row.Place)
	for _, sign in ipairs(row.Signs) do bump(sum.Signs, sign) end
	for i, info in ipairs(VisitConfig.Lengths) do
		if row.Long < info.Most then
			bump(sum.Length, "s" .. i)
			break
		end
	end
	local last = 0
	for i, at in ipairs(row.At) do -- how long each step took after the one before it
		if at >= 0 then
			if i > 1 then
				bump(sum.StepSum, "s" .. i, at - last)
				bump(sum.StepCount, "s" .. i)
			end
			last = at
		end
	end
	local device = sum.Device[row.Device] or { Visits = 0, Time = 0, Five = 0 }
	sum.Device[row.Device] = device
	bump(device, "Visits")
	bump(device, "Time", row.Long)
	if row.Long >= 300 then bump(device, "Five") end
	bump(sum, "Dives", row.Count.Dives)
	bump(sum, "Caught", row.Count.Caught)
end

local function merge(into, from)
	for key, value in pairs(from) do
		if type(value) == "table" then
			into[key] = into[key] or {}
			merge(into[key], value)
		else
			into[key] = (into[key] or 0) + value
		end
	end
end

function VisitService:_close(player, shut)
	local visit = self.Visits[player]
	if not visit then return end
	self.Visits[player] = nil
	visit.Staff = self.Services.AdminService:GetRole(player) ~= nil or visit.Staff or nil
	local row = visit:Close(shut)
	local day = dayOf(row.Time)
	table.insert(self.Queue, { Key = hourKey(day, math.floor(row.Time % 86400 / 3600)), Row = row })
	self.Sums[day] = self.Sums[day] or {}
	local sum = self.Sums[day]
	sum.Hours = sum.Hours or {}
	bump(sum.Hours, "h" .. math.floor(row.Time % 86400 / 3600))
	-- staff and closing servers would bend the numbers
	if TEST == "" and (row.Staff or shut) then return end
	local group = row.New ~= false and "New" or "Back" -- somebody who left before the save was open counts as new
	sum[group] = sum[group] or {}
	count(sum[group], row)
end

function VisitService:Flush()
	if not self.Store or self.Flushing then return end
	self.Flushing = true
	local queue, sums, byKey = self.Queue, self.Sums, {}
	self.Queue, self.Sums = {}, {}
	for _, item in ipairs(queue) do
		byKey[item.Key] = byKey[item.Key] or {}
		table.insert(byKey[item.Key], item.Row)
	end
	for key, rows in pairs(byKey) do
		local ok = pcall(function()
			self.Store:UpdateAsync(key, function(list)
				list = list or {}
				for _, row in ipairs(rows) do table.insert(list, row) end
				while #list > VisitConfig.MostRows do table.remove(list, 1) end
				return list
			end)
		end)
		if not ok then
			for _, row in ipairs(rows) do table.insert(self.Queue, { Key = key, Row = row }) end -- again next time
		end
	end
	for day, sum in pairs(sums) do
		local ok = pcall(function()
			self.Store:UpdateAsync(sumKey(day), function(old)
				old = old or {}
				merge(old, sum)
				return old
			end)
		end)
		if not ok then
			self.Sums[day] = self.Sums[day] or {}
			merge(self.Sums[day], sum)
		end
	end
	self.Flushing = nil
end

-- reading ------------------------------------------------------------------------------------------

function VisitService:_read(key)
	local kept = self.Cache[key]
	if kept and os.clock() - kept.At < FRESH then return kept.Value end
	if not self.Store then return nil end
	local ok, value = pcall(function() return self.Store:GetAsync(key) end)
	if not ok then return kept and kept.Value, true end
	self.Cache[key] = { At = os.clock(), Value = value }
	return value
end

local function brief(row)
	local copy = table.clone(row)
	copy.Events, copy.At = nil, nil
	return copy
end

-- the totals of a day. ago is 0 for today.
function VisitService:AskSum(ago)
	ago = type(ago) == "number" and math.clamp(math.floor(ago), 0, VisitConfig.KeepDays - 1) or 0
	local day = dayOf(os.time()) - ago
	local saved, failed = self:_read(sumKey(day))
	local sum = {}
	merge(sum, saved or {})
	merge(sum, self.Sums[day] or {}) -- what this server has not written yet
	return { Sum = sum, Failed = failed, Start = day * 86400 }
end

-- visits of a day, the newest first. before is the hour the page before ended at.
function VisitService:AskList(ago, before)
	local answer = self:AskSum(ago)
	local day, rows = math.floor(answer.Start / 86400), {}
	local hour = type(before) == "number" and math.clamp(math.floor(before), 0, 24) or 24
	while hour > 0 and #rows < VisitConfig.Page do
		hour = hour - 1
		if answer.Sum.Hours and answer.Sum.Hours["h" .. hour] then
			local key = hourKey(day, hour)
			local list = {}
			for _, row in ipairs(self:_read(key) or {}) do table.insert(list, brief(row)) end
			for _, item in ipairs(self.Queue) do
				if item.Key == key then table.insert(list, brief(item.Row)) end
			end
			table.sort(list, function(a, b) return a.Time > b.Time end)
			for _, row in ipairs(list) do
				row.Hour, row.Day = hour, day
				table.insert(rows, row)
			end
		end
	end
	return { Rows = rows, Next = hour > 0 and hour or nil, Failed = answer.Failed }
end

function VisitService:AskLive()
	local rows = {}
	for player, visit in pairs(self.Visits) do
		visit.Staff = self.Services.AdminService:GetRole(player) ~= nil or nil
		local row = visit:GetRow()
		row.Live = true
		table.insert(rows, row)
	end
	table.sort(rows, function(a, b) return a.Time > b.Time end)
	return { Rows = rows }
end

function VisitService:AskOne(id, day, hour)
	if type(id) ~= "string" then return nil end
	for _, visit in pairs(self.Visits) do
		if visit.Id == id then
			local row = visit:GetRow(true)
			row.Live = true
			return row
		end
	end
	if type(day) ~= "number" or type(hour) ~= "number" or day % 1 ~= 0 or hour % 1 ~= 0 or hour < 0 or hour > 23 or dayOf(os.time()) - day > VisitConfig.KeepDays then return nil end
	local key = hourKey(day, hour)
	for _, item in ipairs(self.Queue) do
		if item.Row.Id == id then return item.Row end
	end
	for _, row in ipairs(self:_read(key) or {}) do
		if row.Id == id then return row end
	end
	return nil
end

-- days that are too old are taken out, the first time any server runs on a new day
function VisitService:_clean()
	local day = dayOf(os.time())
	local first = false
	local ok = pcall(function()
		self.Store:UpdateAsync(TEST .. "cleaned", function(last)
			first = last ~= day
			return first and day or nil
		end)
	end)
	if not ok or not first then return end
	for old = day - VisitConfig.KeepDays - 2, day - VisitConfig.KeepDays - 1 do
		pcall(function() self.Store:RemoveAsync(sumKey(old)) end)
		for hour = 0, 23 do
			pcall(function() self.Store:RemoveAsync(hourKey(old, hour)) end)
			task.wait(1)
		end
	end
end

function VisitService:Start()
	if not VisitConfig.On then return end
	Players.PlayerAdded:Connect(function(player) self:Get(player) end)
	for _, player in ipairs(Players:GetPlayers()) do self:Get(player) end
	Players.PlayerRemoving:Connect(function(player) self:_close(player, self.Closing) end)
	local remote = Instance.new("RemoteEvent")
	remote.Name = "VisitRemote"
	remote.Parent = ReplicatedStorage
	remote.OnServerEvent:Connect(function(player, what, detail)
		local visit = self.Visits[player]
		if visit and type(what) == "string" then visit:Screen(what, detail) end
	end)
	task.spawn(function()
		while true do
			task.wait(VisitConfig.Flush)
			for player, visit in pairs(self.Visits) do
				visit:Step()
				visit.Staff = visit.Staff or self.Services.AdminService:GetRole(player) ~= nil or nil
			end
			self:Flush()
		end
	end)
	if self.Store then task.delay(90, function() self:_clean() end) end
	game:BindToClose(function()
		self.Closing = true
		for player in pairs(self.Visits) do self:_close(player, true) end
		while self.Flushing do task.wait() end
		self:Flush()
	end)
end

return VisitService
