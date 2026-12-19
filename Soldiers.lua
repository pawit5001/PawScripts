--// ============================================================
--// PawSHOP | SOLDIERS — Main Gate Duty (เวรประตูหลัก ทอ.)
--// ============================================================
--//  - Auto enter duty: WALKS to the duty book like a normal player
--//      (PathfindingService + Humanoid:MoveTo, default WalkSpeed,
--//      obstacle avoidance, NEVER teleports), then signs DutyPrompt
--//      ("ลงชื่อ") and stays on duty
--//  - Auto click "อยู่" when the game's random idle check pops up
--//  - Roblox anti-AFK (20-minute idle kick)
--//  - Auto eat / drink when Hunger or Thirst <= 10%
--//      eat from SurvivalBag first, then WALK to the shop like a normal
--//      player (PathfindingService + Humanoid:MoveTo, default WalkSpeed,
--//      obstacle avoidance, NEVER teleports), buys ONLY:
--//        drink_water     = น้ำเปล่าขวด        (+35 น้ำ, ฿10, shop_26)
--//        box_chicken_rice= ข้าวกล่องข้าวมันไก่ (+60 หิว, ฿50, shop_24)
--//      then walks back to where the trip started.
--//      personal bottle (SurvivalBottle) is sipped first if available
--//  - Auto outfit: if not wearing saved outfit slot 1 ("ชุดของฉัน" ช่อง 1),
--//      walks to the nearest locker prompt and wears it, then walks back.
--//  - Toggleable GUI panel, RightShift = hide / show
--//
--//  Re-executing this script stops the previous instance first.
--//
--//  Game API (discovered on client, PlaceId 84297060707873)
--//   UI    : PlayerGui.MainGateDutyUI
--//             .Duty  (CanvasGroup)  Visible = true while on duty
--//             .Duty.Frame.TextLabels "อีก 9:16  ได้ +5" / "โทษ ..."
--//             .Still (CanvasGroup)  idle check popup
--//             .Still.Frame.TextButton  "อยู่" -> Event:FireServer("still")
--//   Prompt: Workspace.Military.Camps.Air.GuardHouse_RTAF_*/Props/
--//             MainGateDuty_*/DutyBook/DutyPrompt
--//             ActionText "ลงชื่อ" (off duty) / "ออกเวร" (on duty)
--//             Server blocks eating while on duty ("ห้ามกินระหว่างเข้าเวร")
--//   Survival:
--//             LP attributes: Hunger, Thirst, SurvivalBag ("id*count|..."),
--//                            SurvivalBottle (sips), SurvivalEating, WalletBal
--//             ReplicatedStorage.Survival.Action RemoteFunction
--//               use: { op="use", item="box_chicken_rice" | "drink_water" | "bottle_basic" }
--//               buy: { op="buy", point="shop_24" (ข้าวกล่อง) | "shop_26" (เครื่องดื่ม), item=id }
--//               buy requires standing near that shop point (else "อยู่ไกลร้านเกินไป")
--//             Prompts inside WelfareShop_Air have attribute SurvivalId = shop_xx
--//             Fire the shop ProximityPrompt (opens shop) BEFORE calling buy.
--//   Wardrobe: ReplicatedStorage.Wardrobe
--//             .Outfits RemoteFunction: InvokeServer("get") -> { slots = { [1]={ ids={...} } } }
--//             .Wear RemoteEvent: FireServer(ids, WardrobePrompt) while near the locker
--//             char attribute "WardrobeOutfit" = "id1,id2,..." while dressed
--// ============================================================

if not game:IsLoaded() then game.Loaded:Wait() end

local Players = game:GetService("Players")
local LP = Players.LocalPlayer
local PG = LP:WaitForChild("PlayerGui")
local WS = game:GetService("Workspace")
local RS = game:GetService("ReplicatedStorage")
local UIS = game:GetService("UserInputService")
local VU = game:GetService("VirtualUser")
local PathfindingService = game:GetService("PathfindingService")
local VIM = nil
pcall(function() VIM = game:GetService("VirtualInputManager") end)

local GENV = (getgenv and getgenv()) or _G

--// ---- single instance ------------------------------------------------
if type(GENV.PawSoldiersStop) == "function" then pcall(GENV.PawSoldiersStop) end
local TOKEN = {}
local CLEANUP = {}
local function alive() return GENV.PawSoldiersToken == TOKEN end
GENV.PawSoldiersToken = TOKEN
GENV.PawSoldiersStop = function()
    if GENV.PawSoldiersToken ~= TOKEN then return end
    GENV.PawSoldiersToken = nil
    for _, fn in ipairs(CLEANUP) do pcall(fn) end
end

--// ---- config ---------------------------------------------------------
local CFG = {
    AutoDuty     = true,   -- trigger DutyPrompt ("ลงชื่อ") when off duty
    AutoStill    = true,   -- click "อยู่" when the idle check appears
    AntiAfk      = true,   -- answer Roblox Idled (20-min kick)
    AutoEat      = true,   -- eat/drink when Hunger/Thirst <= EatAt
    AutoBuy      = true,   -- walk to shop, buy, walk back when bag is empty
    AutoOutfit   = true,   -- walk to locker and wear saved outfit slot 1 if not dressed
    AutoRun      = true,   -- hold LeftShift (game sprint) on long walks like a player
    StepAway     = true,   -- after signing the duty book, step off the desk
    RunMinDist   = 24,     -- run only when remaining path is longer than this (studs)
    StockUp      = true,   -- keep a stock of food/water in the bag
    StockTo      = 3,      -- buy up to this many of each
    RestockAt    = 1,      -- go shopping again when this many (or fewer) are left
    EatAt        = 10,     -- hard threshold % (on duty / when it must buy food)
    EatOffDuty   = 10,     -- off duty eat threshold % (raise e.g. to 40 to eat earlier between duties)
    Wander       = true,   -- on duty: now and then walk to another random spot near the book
    WanderRadius = 8,      -- how far from the duty book we may stand (studs)
    StillDelayMin = 0.10,
    StillDelayMax = 0.35,
}
_G.PawSoldiersCfg = CFG

--// ---- saved config: survives re-execute / rejoin ----------------------
--// file in the executor workspace; holds toggles/numbers + remembered map positions
local X = { mem = {}, bornAt = os.clock(), outfitFails = 0 }
do
    local HS = game:GetService("HttpService")
    local FILE = "PawSoldiers_cfg.json"
    local function fsOk() return type(readfile) == "function" and type(writefile) == "function" end
    function X.load()
        if not fsOk() then return end
        local ok, raw = pcall(function()
            if type(isfile) == "function" and not isfile(FILE) then return nil end
            return readfile(FILE)
        end)
        if not (ok and type(raw) == "string" and raw ~= "") then return end
        local ok2, data = pcall(function() return HS:JSONDecode(raw) end)
        if not (ok2 and type(data) == "table") then return end
        if type(data.cfg) == "table" then
            for k, v in pairs(data.cfg) do
                if CFG[k] ~= nil and type(v) == type(CFG[k]) then CFG[k] = v end
            end
        end
        if type(data.mem) == "table" then X.mem = data.mem end
    end
    function X.save()
        if not fsOk() then return end
        local cfg = {}
        for k, v in pairs(CFG) do
            if type(v) == "boolean" or type(v) == "number" then cfg[k] = v end
        end
        pcall(function() writefile(FILE, HS:JSONEncode({ v = 1, cfg = cfg, mem = X.mem })) end)
    end
end
X.load()

local STATS = {
    Sign = 0, Still = 0, Afk = 0, Eat = 0, Buy = 0, Outfit = 0,
    DutyWalking = false,
    SurvivalMsg = "ปกติ",
}
_G.PawSoldiersStats = STATS

local function log(fmt, ...)
    print("[PawSoldiers] " .. string.format(fmt, ...))
end

--// ---- survival definitions -------------------------------------------
local SurvFolder = RS:FindFirstChild("Survival") or RS:WaitForChild("Survival", 5)
local SurvAction = SurvFolder and SurvFolder:FindFirstChild("Action")
local SConfig = nil
do
    local cfg = SurvFolder and SurvFolder:FindFirstChild("Config")
    if cfg then
        local ok, res = pcall(require, cfg)
        if ok and type(res) == "table" then SConfig = res end
    end
end

local FALLBACK_META = {
    drink_water      = { th = "น้ำเปล่าขวด", price = 10, t = 35, eat = 2, kind = "bag" },
    box_chicken_rice = { th = "ข้าวกล่องข้าวมันไก่", price = 50, h = 60, eat = 8, kind = "bag" },
    bottle_basic     = { th = "ขวดน้ำส่วนตัว", t = 20, eat = 2, kind = "container", sips = 3 },
    box_kaprao       = { th = "ข้าวกล่องกะเพรา", price = 60, h = 65, eat = 8, kind = "bag" },
    snack_sandwich   = { th = "แซนด์วิช", price = 30, h = 20, eat = 4, kind = "bag" },
    snack_bread      = { th = "ขนมปัง", price = 20, h = 15, eat = 3, kind = "bag" },
    snack_chips      = { th = "มันฝรั่งทอดทหารไทย", price = 15, h = 10, eat = 3, kind = "bag" },
    drink_electrolyte = { th = "เครื่องดื่มเกลือแร่", price = 25, t = 70, eat = 2, kind = "bag" },
    drink_milk       = { th = "นมกล่อง", price = 15, t = 15, eat = 2, kind = "bag" },
}
local function itemMeta(id)
    if SConfig and type(SConfig.ITEMS) == "table" and type(SConfig.ITEMS[id]) == "table" then
        return SConfig.ITEMS[id]
    end
    return FALLBACK_META[id] or { th = id }
end

local BAG_FOOD  = { "box_chicken_rice", "box_kaprao", "snack_sandwich", "snack_bread", "snack_chips" }
local BAG_DRINK = { "drink_water", "drink_electrolyte", "drink_milk" }
local BUY_FOOD_ID, BUY_FOOD_SHOP   = "box_chicken_rice", "shop_24" -- ข้าวกล่อง (older map id)
local BUY_DRINK_ID, BUY_DRINK_SHOP = "drink_water", "shop_26"      -- เครื่องดื่ม (older map id)
-- current map: ข้าวกล่อง = shop_18, เครื่องดื่ม = shop_10 -> resolved by prompt label
local SHOP_LABEL = { shop_24 = "ข้าวกล่อง", shop_26 = "เครื่องดื่ม" }

--// ---- state ----------------------------------------------------------
local nextSignAt = 0
local stillPendingAt = 0
local lastStillClickAt = 0
local cachedPrompt = nil
local lastPromptScan = 0
local lastActionAt = 0
local survivalHold = false
local outfitHold = false
local dutyHold = false
local walkBusy = false
local survivalPausedUntil = 0
local nextOutfitTryAt = 0
local nextRestockAt = 0
local nextDutyWalkAt = 0
local outfitReady = false
local outfitMsg = "-"
local dutyMsg = ""
local safeSpotCache = {}
local wardrobeCache = {}
local wardrobeCacheAt = 0
local savedOutfitCache = nil
local savedOutfitCacheAt = 0

--// walking: normal Humanoid speed, pathfinding around static obstacles, jump on
--// waypoint Jump actions / when blocked, local sidestep around characters & props
local PATH_PARAMS = {
    AgentRadius = 2.4,
    AgentHeight = 5.2,
    AgentCanJump = true,
    AgentJumpHeight = 7,
    AgentMaxSlope = 45,
    WaypointSpacing = 5,
}

local GREEN  = Color3.fromRGB(64, 220, 140)
local YELLOW = Color3.fromRGB(245, 200, 80)
local GRAY   = Color3.fromRGB(162, 172, 190)
local BLUE   = Color3.fromRGB(120, 190, 245)

--// ---- helpers: game state -------------------------------------------
local function getDutyUI()
    local ui = PG:FindFirstChild("MainGateDutyUI")
    if not ui then return nil end
    local duty  = ui:FindFirstChild("Duty")
    local still = ui:FindFirstChild("Still")
    local frame = still and still:FindFirstChild("Frame")
    local btn   = frame and frame:FindFirstChild("TextButton")
    return ui, duty, still, btn
end

local function getDutyLabels(duty)
    local timerTxt, penaltyTxt = "", ""
    if not duty then return timerTxt, penaltyTxt end
    local frame = duty:FindFirstChild("Frame")
    if not frame then return timerTxt, penaltyTxt end
    for _, d in ipairs(frame:GetChildren()) do
        if d:IsA("TextLabel") then
            local t = d.Text or ""
            if t:find("อีก") then
                timerTxt = t
            elseif t:find("โทษ") then
                penaltyTxt = t
            end
        end
    end
    return timerTxt, penaltyTxt
end

local function getStillLabels(still)
    local title, sub = "", ""
    if not still then return title, sub end
    local frame = still:FindFirstChild("Frame")
    if not frame then return title, sub end
    local labels = {}
    for _, d in ipairs(frame:GetChildren()) do
        if d:IsA("TextLabel") then labels[#labels + 1] = d.Text or "" end
    end
    title = labels[1] or ""
    sub = labels[2] or ""
    return title, sub
end

local function findDutyPrompt()
    if cachedPrompt and cachedPrompt:IsDescendantOf(WS) then return cachedPrompt end
    cachedPrompt = nil
    if os.clock() - lastPromptScan < 2 then return nil end
    lastPromptScan = os.clock()
    for _, d in ipairs(WS:GetDescendants()) do
        if d:IsA("ProximityPrompt") then
            if d.Name == "DutyPrompt" then
                cachedPrompt = d
                return d
            end
            if d.ActionText == "ลงชื่อ" and d.ObjectText == "สมุดเวร" then
                cachedPrompt = d
                return d
            end
        end
    end
    return nil
end

local function promptBasePart(prompt)
    local p = prompt
    while p and not p:IsA("BasePart") do
        p = p.Parent
    end
    return p
end

local function promptDistance(prompt)
    local ch = LP.Character
    local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
    local part = prompt and promptBasePart(prompt)
    if not (hrp and part) then return nil end
    return (part.Position - hrp.Position).Magnitude
end

local function clickButton(btn)
    if not btn then return false end
    local fired = false
    if getconnections then
        pcall(function()
            for _, conn in ipairs(getconnections(btn.Activated)) do
                conn:Fire()
                fired = true
            end
        end)
        if fired then return true end
    end
    if firesignal then
        return pcall(firesignal, btn.Activated)
    end
    return false
end

local function firePrompt(prompt)
    if not prompt then return false end
    if fireproximityprompt then
        return pcall(fireproximityprompt, prompt)
    end
    local ok = pcall(function()
        prompt:InputHoldBegin()
        if (prompt.HoldDuration or 0) > 0 then task.wait(prompt.HoldDuration) end
        prompt:InputHoldEnd()
    end)
    return ok
end

--// ---- survival helpers ------------------------------------------------
local function parseBag()
    local s = LP:GetAttribute("SurvivalBag") or ""
    local counts, order = {}, {}
    for entry in string.gmatch(s, "[^|]+") do
        local id, n = string.match(entry, "^%s*([%w_%-]+)%*(%d+)")
        if not id then id, n = string.match(entry, "^%s*([%w_%-]+):(%d+)") end
        if not id then id = string.match(entry, "^%s*([%w_%-]+)") n = 1 end
        if id then
            counts[id] = (counts[id] or 0) + (tonumber(n) or 1)
            if not table.find(order, id) then order[#order + 1] = id end
        end
    end
    return counts, order
end

local function bagSummary()
    local counts, order = parseBag()
    if #order == 0 then return "-" end
    local parts = {}
    for _, id in ipairs(order) do
        local meta = itemMeta(id)
        local n = counts[id] or 0
        parts[#parts + 1] = tostring(meta.th or id) .. " x" .. n
    end
    return table.concat(parts, ", ")
end

local function pickBagItem(ids, counts)
    for _, id in ipairs(ids) do
        if (counts[id] or 0) > 0 then return id end
    end
end

local function getSurvivalLevels()
    local h = tonumber(LP:GetAttribute("Hunger")) or 100
    local t = tonumber(LP:GetAttribute("Thirst")) or 100
    return h, t
end

--// eating is impossible on duty, so between duties eat earlier (EatOffDuty %);
--// buying food/drink with money still only happens at the hard threshold (EatAt %)
local function effectiveEdge()
    local _, duty = getDutyUI()
    if duty and duty.Visible then return CFG.EatAt or 10 end
    return CFG.EatOffDuty or CFG.EatAt or 10
end

local function survivalNeeded()
    if not CFG.AutoEat then return false end
    local h, t = getSurvivalLevels()
    local edge = effectiveEdge()
    return h <= edge or t <= edge
end

local function invokeAction(payload)
    if not SurvAction then return { ok = false, msg = "ยังไม่พบ Survival.Action" } end
    local wait = 0.38 - (os.clock() - lastActionAt)
    if wait > 0 then task.wait(wait) end
    lastActionAt = os.clock()
    local ok, res = pcall(function() return SurvAction:InvokeServer(payload) end)
    if ok and type(res) == "table" then return res end
    return { ok = false, msg = tostring(res) }
end

local function waitEatingDone(itemId, maxWait)
    local t0 = os.clock()
    local seen = false
    while alive() and (os.clock() - t0) < (maxWait or 12) do
        local eating = LP:GetAttribute("SurvivalEating")
        if eating then seen = true end
        if seen and not eating then return true end
        if (not seen) and (os.clock() - t0) > 1.2 then return true end
        task.wait(0.1)
    end
    return true
end

local function tryUse(itemId, kind)
    local meta = itemMeta(itemId)
    local beforeBag = LP:GetAttribute("SurvivalBag") or ""
    local beforeBottle = tonumber(LP:GetAttribute("SurvivalBottle")) or 0
    local res = invokeAction({ op = "use", item = itemId })
    if res.ok then
        waitEatingDone(itemId, (tonumber(meta.eat) or 4) + 5)
        STATS.Eat = STATS.Eat + 1
        STATS.SurvivalMsg = (kind == "drink" and "ดื่ม " or "กิน ") .. tostring(meta.th or itemId)
        return true, res.msg
    end
    -- maybe server accepted but returned no ok flag: check state change
    if LP:GetAttribute("SurvivalEating") then
        waitEatingDone(itemId, (tonumber(meta.eat) or 4) + 5)
        STATS.Eat = STATS.Eat + 1
        STATS.SurvivalMsg = (kind == "drink" and "ดื่ม " or "กิน ") .. tostring(meta.th or itemId)
        return true, res.msg
    end
    task.wait(0.25)
    if (LP:GetAttribute("SurvivalBag") or "") ~= beforeBag
        or (tonumber(LP:GetAttribute("SurvivalBottle")) or 0) ~= beforeBottle then
        STATS.Eat = STATS.Eat + 1
        return true, res.msg
    end
    return false, res.msg
end

local function getCharParts()
    local ch = LP.Character
    if not ch then return nil end
    local hum = ch:FindFirstChildOfClass("Humanoid")
    local hrp = ch:FindFirstChild("HumanoidRootPart")
    if not (hum and hrp and hum.Health > 0 and hrp.Parent) then return nil end
    return ch, hum, hrp
end

--// movement driver. Humanoid:MoveTo leaves Humanoid.MoveDirection at 0, so the game's
--// Locomotion script never animates us and we fall back to the stock Roblox walk (looks
--// like an NPC). Instead feed Humanoid:Move every frame, exactly like keyboard input.
local RunService = game:GetService("RunService")
local moveTarget = nil
local function goTo(pos) moveTarget = pos end
pcall(function() RunService:UnbindFromRenderStep("PawSoldiersMove") end)
pcall(function()
    RunService:BindToRenderStep("PawSoldiersMove", Enum.RenderPriority.Last.Value, function()
        local t = moveTarget
        if not t then return end
        local _, hum, hrp = getCharParts()
        if not (hum and hrp) then return end
        local d = Vector3.new(t.X - hrp.Position.X, 0, t.Z - hrp.Position.Z)
        if d.Magnitude < 0.5 then
            hum:Move(Vector3.zero, false)
        else
            hum:Move(d.Unit, false)
        end
    end)
end)
CLEANUP[#CLEANUP + 1] = function()
    moveTarget = nil
    pcall(function() RunService:UnbindFromRenderStep("PawSoldiersMove") end)
end

local function stopMoving(hum, hrp)
    moveTarget = nil
    if hum and hrp then
        pcall(function()
            hum:Move(Vector3.zero, false)
            hum:MoveTo(hrp.Position)
        end)
    end
end

local function getShopPoint(shopId)
    -- cached
    local cached = safeSpotCache["point_" .. shopId]
    if cached and cached.prompt and cached.part and cached.prompt:IsDescendantOf(WS) then return cached end
    local bank = WS:FindFirstChild("Military")
    local function scan(root)
        if not root then return nil end
        for _, d in ipairs(root:GetDescendants()) do
            if d:IsA("ProximityPrompt") and d:GetAttribute("SurvivalId") == shopId then
                local part = promptBasePart(d) or d.Parent
                return { prompt = d, part = part }
            end
        end
        return nil
    end
    local air = bank and bank:FindFirstChild("Camps") and bank.Camps:FindFirstChild("Air")
    local info = scan(air)
    if not info then info = scan(WS) end
    -- shop ids change between map versions: fall back to the label shown on the prompt
    local label = SHOP_LABEL[shopId]
    if not info and label then
        local function scanLabel(root)
            if not root then return nil end
            for _, d in ipairs(root:GetDescendants()) do
                local id = d:IsA("ProximityPrompt") and d:GetAttribute("SurvivalId")
                if id and tostring(id):find("^shop_") and d.ObjectText == label then
                    return { prompt = d, part = promptBasePart(d) or d.Parent, id = tostring(id) }
                end
            end
            return nil
        end
        info = scanLabel(air) or scanLabel(WS)
    end
    if info and not info.id then info.id = shopId end
    if info then safeSpotCache["point_" .. shopId] = info end
    return info
end

--// ground spots around a prompt.
--// Only accepts real walkable floor at the dominant ground height around the
--// prompt (never table/desk/seat tops), with full humanoid clearance, so the
--// character walks to a clear standing spot instead of pushing into furniture.
local function spotRadiusFor(prompt)
    local md = (prompt and prompt.MaxActivationDistance) or 6
    return math.max(2.6, math.min(md - 1.6, 6.0))
end

local function collectSpotsAround(origin, fromPos, maxRadius, minRadius, shuffle)
    local maxR = maxRadius or 4.4
    local minR = minRadius or 0
    local ch = LP.Character
    local exclude = {}
    if ch then exclude[#exclude + 1] = ch end
    local rayParams = RaycastParams.new()
    rayParams.FilterType = Enum.RaycastFilterType.Exclude
    rayParams.FilterDescendantsInstances = exclude
    pcall(function() rayParams.RespectCanCollide = true end)

    -- pass 1: sample collidable top surfaces around the prompt
    local raw, seen = {}, {}
    local rayStartY = origin.Y + 2
    for _, r in ipairs({ 2.0, 2.5, 3.0, 3.6, 4.2, 4.8, 5.4, 6.0, 7.2, 8.5, 10, 12 }) do
        if r <= maxR + 0.05 and r >= minR - 0.05 then
            for ang = 0, 345, 15 do
                local rad = math.rad(ang)
                local cx = origin.X + math.cos(rad) * r
                local cz = origin.Z + math.sin(rad) * r
                local key = string.format("%d:%d", math.floor(cx * 4 + 0.5), math.floor(cz * 4 + 0.5))
                if not seen[key] then
                    seen[key] = true
                    local down = WS:Raycast(Vector3.new(cx, rayStartY, cz), Vector3.new(0, -24, 0), rayParams)
                    if down and down.Instance and down.Instance.CanCollide and down.Normal.Y >= 0.8 then
                        raw[#raw + 1] = {
                            x = cx, z = cz, r = r, ang = ang,
                            y = down.Position.Y, part = down.Instance,
                        }
                    end
                end
            end
        end
    end
    if #raw == 0 then return {} end

    -- dominant ground height around the prompt (ignores elevated desktop/seat tops)
    local buckets = {}
    for _, h in ipairs(raw) do
        local b = math.floor(h.y / 0.5 + 0.5)
        local e = buckets[b]
        if not e then e = { n = 0, sum = 0 }; buckets[b] = e end
        e.n = e.n + 1
        e.sum = e.sum + h.y
    end
    local bestB, bestN
    for b, e in pairs(buckets) do
        if not bestN or e.n > bestN or (e.n == bestN and b < bestB) then
            bestB, bestN = b, e.n
        end
    end
    local floorY = buckets[bestB].sum / buckets[bestB].n

    -- pass 2: keep only floor-level spots with full body clearance
    local results = {}
    for _, h in ipairs(raw) do
        if math.abs(h.y - floorY) <= 1.15 then
            local center = Vector3.new(h.x, h.y + 2.95, h.z)
            local blocked = false
            for _, q in ipairs(WS:GetPartBoundsInBox(CFrame.new(center), Vector3.new(2.6, 5.0, 2.6))) do
                if q.CanCollide and q ~= h.part and not (ch and q:IsDescendantOf(ch)) then
                    blocked = true
                    break
                end
            end
            if not blocked then
                local angleScore = 0
                if fromPos then
                    local want = Vector3.new(fromPos.X - origin.X, 0, fromPos.Z - origin.Z)
                    local dir = Vector3.new(h.x - origin.X, 0, h.z - origin.Z)
                    if want.Magnitude > 0.1 and dir.Magnitude > 0.1 then
                        angleScore = dir.Unit:Dot(want.Unit)
                    end
                end
                results[#results + 1] = {
                    pos = Vector3.new(h.x, h.y + 3, h.z),
                    radius = h.r,
                    score = h.r - 1.1 * angleScore,
                }
            end
        end
    end
    if shuffle then
        for i = #results, 2, -1 do
            local j = math.random(i)
            results[i], results[j] = results[j], results[i]
        end
    else
        table.sort(results, function(a, b)
            if math.abs(a.score - b.score) > 0.001 then return a.score < b.score end
            if math.abs(a.radius - b.radius) > 0.01 then return a.radius < b.radius end
            return false
        end)
    end
    local spots = {}
    for i = 1, math.min(#results, 20) do
        spots[i] = { pos = results[i].pos, radius = results[i].radius }
    end
    return spots
end

--// model behind a part that has a Humanoid (another player / NPC blocker)
local function blockingCharacter(hrpPos, dir)
    local center = hrpPos + dir * 2.6 + Vector3.new(0, 0.5, 0)
    for _, p in ipairs(WS:GetPartBoundsInBox(CFrame.new(center), Vector3.new(2.6, 3.2, 2.6))) do
        if p:IsA("BasePart") and p.CanCollide ~= false and not p:IsDescendantOf(LP.Character) then
            local model = p:FindFirstAncestorOfClass("Model")
            while model do
                if model ~= LP.Character and model:FindFirstChildOfClass("Humanoid") then
                    return model
                end
                model = model:FindFirstAncestorOfClass("Model")
            end
        end
    end
    return nil
end

--// sidestep to an open side spot around an obstacle, like a person stepping around
local function sidestep(hrpPos, dir, hum)
    local left = Vector3.new(-dir.Z, 0, dir.X)
    local right = -left
    local opts = (math.random() < 0.5) and { left, right } or { right, left }
    local rp = RaycastParams.new()
    rp.FilterType = Enum.RaycastFilterType.Exclude
    rp.FilterDescendantsInstances = { LP.Character }
    for _, side in ipairs(opts) do
        local hit = WS:Raycast(hrpPos + Vector3.new(0, 0.8, 0), side * 3.4, rp)
        if not (hit and hit.Instance and hit.Instance.CanCollide) then
            goTo(hrpPos + side * 2.6 + dir * 0.6)
            return true
        end
    end
    return false
end

--// run like a player: hold LeftShift (the game's own sprint, stamina + hunger/thirst cost)
local runKeyDown = false
local function setRun(on)
    if on == runKeyDown then return end
    runKeyDown = on
    if VIM then
        pcall(function() VIM:SendKeyEvent(on, Enum.KeyCode.LeftShift, false, game) end)
    end
end
CLEANUP[#CLEANUP + 1] = function() setRun(false) end

local runBonusRemain = 0 -- extra distance beyond the current path (long multi-hop trips)

local function sprintingNow()
    local ps = LP:FindFirstChild("PlayerScripts")
    local sp = ps and ps:FindFirstChild("Sprint")
    return sp and sp:GetAttribute("Sprinting") == true
end

local function staminaNow()
    local ps = LP:FindFirstChild("PlayerScripts")
    local sp = ps and ps:FindFirstChild("Sprint")
    return sp and tonumber(sp:GetAttribute("Stamina")) or nil
end

--// can we cut the corner straight to the next waypoint (clear, flat, ground below)?
local function clearShortcut(a, wpA, wpB)
    if wpA.Action == Enum.PathWaypointAction.Jump or wpB.Action == Enum.PathWaypointAction.Jump then return false end
    local b = wpB.Position
    if math.abs(b.Y - a.Y) > 3.2 then return false end
    local flatV = Vector3.new(b.X - a.X, 0, b.Z - a.Z)
    if flatV.Magnitude < 2 or flatV.Magnitude > 16 then return false end
    local rp = RaycastParams.new()
    rp.FilterType = Enum.RaycastFilterType.Exclude
    rp.FilterDescendantsInstances = { LP.Character }
    for _, h in ipairs({ -1.4, 0.6 }) do
        local o = Vector3.new(a.X, a.Y + h, a.Z)
        local hit = WS:Raycast(o, Vector3.new(flatV.X, 0, flatV.Z), rp)
        if hit and hit.Instance and hit.Instance.CanCollide then return false end
    end
    -- ground must exist below the straight line (no gaps / edges)
    for _, f in ipairs({ 0.33, 0.66, 1 }) do
        local px, pz = a.X + flatV.X * f, a.Z + flatV.Z * f
        local down = WS:Raycast(Vector3.new(px, a.Y, pz), Vector3.new(0, -9, 0), rp)
        if not (down and down.Instance and down.Instance.CanCollide and math.abs(down.Position.Y + 3 - a.Y) <= 3.2) then
            return false
        end
    end
    return true
end

--// follow a computed path waypoint by waypoint; never changes WalkSpeed
local function followPathInner(path, deadline)
    local charRef, hum, hrp = getCharParts()
    if not (charRef and hum and hrp) then return false end
    local wps = path:GetWaypoints()
    if not wps or #wps == 0 then return false end
    local lastPos = hrp.Position
    -- remaining path length after each waypoint (for run / walk decision)
    local rem = {}
    rem[#wps] = 0
    for k = #wps - 1, 1, -1 do rem[k] = rem[k + 1] + (wps[k + 1].Position - wps[k].Position).Magnitude end
    local running = false
    local lastRunPress = 0
    local function updateRun(p, idx)
        local want = running
        if not CFG.AutoRun then
            want = false
        else
            local wpPos = wps[idx].Position
            local remain = Vector3.new(p.X - wpPos.X, 0, p.Z - wpPos.Z).Magnitude + (rem[idx] or 0) + runBonusRemain
            if running then want = remain > 6 else want = remain > (CFG.RunMinDist or 24) end
            -- no stamina gating: keep Shift held, the game's own sprint pauses when
            -- exhausted and resumes by itself once stamina recovers
            local hh, tt = getSurvivalLevels()
            if hh <= 3 or tt <= 3 then want = false end -- starving slows us down anyway
        end
        if want ~= running then
            running = want
            setRun(want)
            lastRunPress = os.clock()
        elseif running and not sprintingNow() and os.clock() - lastRunPress > 0.8 then
            -- the game drops its "Shift held" state when stamina runs out; once stamina has
            -- recovered we must press the key again to resume running
            local st = staminaNow()
            if st == nil or st >= 0.3 then
                setRun(false)
                task.wait(0.06)
                setRun(true)
                lastRunPress = os.clock()
            end
        end
    end
    local stillFor = 0
    local lastAvoid = -10
    local stuckTries = 0
    local i = (#wps > 1) and 2 or 1
    while i <= #wps do
        if not alive() or os.clock() >= deadline then
            local _, h0, r0 = getCharParts(); stopMoving(h0, r0); return false
        end
        local c2, h2, r2 = getCharParts()
        if not (c2 and h2 and r2) or c2 ~= charRef then return false end
        while i < #wps and clearShortcut(r2.Position, wps[i], wps[i + 1]) do i = i + 1 end
        local wp = wps[i]
        local pos = wp.Position
        local isFinal = (i == #wps)
        if wp.Action == Enum.PathWaypointAction.Jump and h2.FloorMaterial ~= Enum.Material.Air then
            h2.Jump = true
        end
        goTo(pos)
        local arriveDist = isFinal and 1.3 or (running and 3.4 or 2.0)
        local wpDeadline = math.min(deadline, os.clock() + 8)
        local reached = false
        while os.clock() < wpDeadline do
            if not alive() then return false end
            local c3, h3, r3 = getCharParts()
            if not (c3 and h3 and r3) or c3 ~= charRef then return false end
            -- accidentally sat on a seat/chair on the way: stand up and keep walking
            if h3.SeatPart or h3.Sit or h3:GetState() == Enum.HumanoidStateType.Seated then
                setRun(false)
                running = false
                h3.Sit = false
                h3.Jump = true
                task.wait(0.5)
                lastPos = r3.Position
                stillFor = 0
            end
            updateRun(r3.Position, i)
            arriveDist = isFinal and 1.3 or (running and 3.4 or 2.0)
            local flat = Vector3.new(r3.Position.X - pos.X, 0, r3.Position.Z - pos.Z).Magnitude
            if flat <= arriveDist and math.abs(r3.Position.Y - pos.Y) <= 6 then
                reached = true
                break
            end
            local moved = (r3.Position - lastPos).Magnitude
            if moved < 0.16 then
                stillFor = stillFor + 0.1
            else
                stillFor = 0
                lastPos = r3.Position
            end
            -- avoid other characters / NPCs standing in the way
            if os.clock() - lastAvoid > 1.2 then
                local dv = Vector3.new(pos.X - r3.Position.X, 0, pos.Z - r3.Position.Z)
                if dv.Magnitude > 1.6 then
                    if blockingCharacter(r3.Position, dv.Unit) then
                        lastAvoid = os.clock()
                        if sidestep(r3.Position, dv.Unit, h3) then
                            lastPos = r3.Position
                            stillFor = 0
                            task.wait(0.32)
                            goTo(pos)
                        end
                    end
                end
            end
            -- physically stuck on an obstacle: step aside + jump, then continue
            if stillFor >= 0.5 then
                if os.clock() - lastAvoid > 0.8 then
                    local dv = Vector3.new(pos.X - r3.Position.X, 0, pos.Z - r3.Position.Z)
                    if dv.Magnitude > 0.1 and sidestep(r3.Position, dv.Unit, h3) then
                        lastAvoid = os.clock()
                        task.wait(0.3)
                    end
                end
                if h3.FloorMaterial ~= Enum.Material.Air then h3.Jump = true end
                goTo(pos)
                lastPos = r3.Position
                stillFor = 0
                stuckTries = stuckTries + 1
                if stuckTries > 4 then
                    stopMoving(h3, r3)
                    return false
                end
            end
            task.wait(0.1)
        end
        if not reached then
            local _, h4, r4 = getCharParts(); stopMoving(h4, r4); return false
        end
        stuckTries = 0
        if isFinal then
            local _, hf, rf = getCharParts(); stopMoving(hf, rf); return true
        end
        i = i + 1
    end
    return true
end

local function followPath(path, deadline)
    local ok, res = pcall(followPathInner, path, deadline)
    setRun(false)
    if not ok then
        log("followPath error: %s", tostring(res))
        return false
    end
    return res
end

--// compute a path that truly ends on the requested spot (not a nearby obstacle base)
local function computePathTo(fromPos, spotPos)
    local path = PathfindingService:CreatePath(PATH_PARAMS)
    local ok = pcall(function() path:ComputeAsync(fromPos, spotPos) end)
    if not (ok and path.Status == Enum.PathStatus.Success) then return nil end
    local wps = path:GetWaypoints()
    if not (wps and #wps > 0) then return nil end
    local endp = wps[#wps].Position
    local flat = Vector3.new(endp.X - spotPos.X, 0, endp.Z - spotPos.Z).Magnitude
    if flat > 1.8 then return nil end
    return path
end

--// walk to the best reachable spot; skip spots that fail / cannot be reached
local function walkToSpots(spots, timeout)
    if not spots or #spots == 0 then return false, nil end
    local deadline = os.clock() + (timeout or 45)
    local attempts = 0
    local failedSpots = {}
    local resultSpot = nil
    walkBusy = true
    local okRun, errRun = pcall(function()
        while attempts < 6 and alive() and os.clock() < deadline do
            attempts = attempts + 1
            local _, hum, hrp = getCharParts()
            if not hum then break end
            local pathChosen, spotChosen = nil, nil
            for _, s in ipairs(spots) do
                if os.clock() >= deadline then break end
                if not failedSpots[s] then
                    local path = computePathTo(hrp.Position, s.pos)
                    if path then
                        pathChosen, spotChosen = path, s
                        break
                    end
                end
            end
            if not pathChosen then break end
            local followed = followPath(pathChosen, deadline)
            local _, _, hrp2 = getCharParts()
            if followed and hrp2 then
                local flat = Vector3.new(hrp2.Position.X - spotChosen.pos.X, 0, hrp2.Position.Z - spotChosen.pos.Z).Magnitude
                if flat <= 2.0 then
                    resultSpot = spotChosen
                    break
                end
            end
            failedSpots[spotChosen] = true
            if os.clock() < deadline then
                local _, h2, r2 = getCharParts()
                if h2 and r2 then
                    if h2.FloorMaterial ~= Enum.Material.Air then h2.Jump = true end
                    task.wait(0.25)
                end
            end
        end
    end)
    local _, hEnd, rEnd = getCharParts()
    stopMoving(hEnd, rEnd)
    walkBusy = false
    if not okRun then
        log("walkToSpots error: %s", tostring(errRun))
        return false, nil
    end
    return resultSpot ~= nil, resultSpot
end

--// after signing in, step a few studs off the desk so we do not block it
local function stepOffDesk(part)
    if not (CFG.StepAway and part) then return false end
    local _, hum, hrp = getCharParts()
    if not (hum and hrp) then return false end
    -- random spot (not always the nearest / same one) so it does not look like a bot
    local R = math.clamp(CFG.WanderRadius or 8, 5, 12)
    local spots = collectSpotsAround(part.Position, hrp.Position, R, 3.6, true)
    if #spots == 0 then return false end
    local reached = walkToSpots(spots, 20)
    if reached then log("moved to a random standing spot near the duty desk") end
    return reached
end

--// ---- outfit helpers --------------------------------------------------
local function getWardrobeRemotes()
    local W = RS:FindFirstChild("Wardrobe")
    if not W then return nil end
    local Outfits = W:FindFirstChild("Outfits")
    local Wear = W:FindFirstChild("Wear")
    if not (Outfits and Wear) then return nil end
    return Outfits, Wear
end

local function getSavedOutfitSlot1()
    if savedOutfitCache and (os.clock() - savedOutfitCacheAt) < 8 then
        return savedOutfitCache.ids, savedOutfitCache.wear
    end
    local Outfits, Wear = getWardrobeRemotes()
    if not (Outfits and Wear) then return nil end
    local ok, res = pcall(function() return Outfits:InvokeServer("get") end)
    if not (ok and type(res) == "table" and type(res.slots) == "table") then
        return nil
    end
    local slot = res.slots[1]
    if type(slot) ~= "table" or type(slot.ids) ~= "table" then return nil end
    local ids = {}
    for i = 1, #slot.ids do ids[#ids + 1] = slot.ids[i] end
    if #ids == 0 then
        for _, v in pairs(slot.ids) do ids[#ids + 1] = v end
    end
    if #ids == 0 then return nil end
    savedOutfitCache = { ids = ids, wear = Wear }
    savedOutfitCacheAt = os.clock()
    return ids, Wear
end

local function outfitMatches(attrVal, ids)
    if type(attrVal) ~= "string" or attrVal == "" then return false end
    local cur = {}
    for id in string.gmatch(attrVal, "[^,]+") do
        local t = string.match(id, "^%s*(.-)%s*$")
        if t ~= "" then cur[#cur + 1] = t end
    end
    if #cur ~= #ids then return false end
    local map = {}
    for _, v in ipairs(cur) do map[v] = (map[v] or 0) + 1 end
    for _, v in ipairs(ids) do
        if not map[v] or map[v] <= 0 then return false end
        map[v] = map[v] - 1
    end
    return true
end

local function findNearestWardrobe()
    local _, _, hrp = getCharParts()
    if not hrp then return nil end
    if #wardrobeCache == 0 or os.clock() - wardrobeCacheAt > 8 then
        wardrobeCache = {}
        for _, d in ipairs(WS:GetDescendants()) do
            if d:IsA("ProximityPrompt") and (d.Name == "WardrobePrompt" or d.ActionText == "แต่งตัว") then
                local p = promptBasePart(d)
                if p and d.Enabled then
                    wardrobeCache[#wardrobeCache + 1] = { prompt = d, part = p }
                end
            end
        end
        wardrobeCacheAt = os.clock()
    end
    local best, bestD
    for _, info in ipairs(wardrobeCache) do
        if info.prompt:IsDescendantOf(WS) and info.part:IsDescendantOf(WS) then
            local dist = (info.part.Position - hrp.Position).Magnitude
            if not bestD or dist < bestD then bestD, best = dist, info end
        end
    end
    return best, bestD
end

--// The map uses StreamingEnabled: far-away shop prompts do not exist on the client until
--// we are close. Walk toward a far goal in hops (~130 studs, real pathfinding on the
--// streamed area, never teleport) until it is near enough for things to stream in.
local function travelToward(goal, timeout)
    local deadline = os.clock() + (timeout or 240)
    local failed = 0
    walkBusy = true
    local result = false
    pcall(function()
        while alive() and os.clock() < deadline do
            local _, hum, hrp = getCharParts()
            if not (hum and hrp) then return end
            local flat = Vector3.new(goal.X - hrp.Position.X, 0, goal.Z - hrp.Position.Z)
            if flat.Magnitude <= 90 then result = true return end
            local hop = math.min(130, flat.Magnitude - 60)
            local rp = RaycastParams.new()
            rp.FilterType = Enum.RaycastFilterType.Exclude
            rp.FilterDescendantsInstances = { LP.Character }
            local moved = false
            for _, ang in ipairs({ 0, 25, -25, 50, -50, 80, -80 }) do
                local dir = (CFrame.Angles(0, math.rad(ang), 0) * CFrame.new(flat.Unit)).Position
                local aim = hrp.Position + dir * hop
                pcall(function() LP:RequestStreamAroundAsync(aim, 2) end)
                local hit = WS:Raycast(aim + Vector3.new(0, 150, 0), Vector3.new(0, -400, 0), rp)
                if hit and hit.Instance and hit.Instance.CanCollide and hit.Normal.Y >= 0.8 then
                    local target = hit.Position + Vector3.new(0, 3, 0)
                    local path = computePathTo(hrp.Position, target)
                    if path then
                        STATS.SurvivalMsg = string.format("เดินไปร้านไกล (เหลือ ~%d ม.)", math.floor(flat.Magnitude))
                        runBonusRemain = math.max(0, flat.Magnitude - hop)
                        followPath(path, deadline)
                        runBonusRemain = 0
                        moved = true
                        break
                    end
                end
            end
            if not moved then
                failed = failed + 1
                if failed >= 3 then return end
                task.wait(1.5) -- let streaming catch up, then retry
            else
                failed = 0
            end
        end
    end)
    walkBusy = false
    local _, h9, r9 = getCharParts()
    stopMoving(h9, r9)
    return result
end

local function shopRootPivot()
    local air = WS:FindFirstChild("Military")
    air = air and air:FindFirstChild("Camps")
    air = air and air:FindFirstChild("Air")
    local shop = air and air:FindFirstChild("WelfareShop_Air")
    if shop then
        local ok, cf = pcall(function() return shop:GetPivot() end)
        if ok then return cf.Position end
    end
    return nil
end

--// how many to buy per shop visit: a full stock (StockTo) so one trip is enough
local function stockQty()
    return (CFG.StockUp and (CFG.StockTo or 3)) or 1
end

local function tryBuy(itemId, shopId, qty, noReturn)
    local meta = itemMeta(itemId)
    local wallet = tonumber(LP:GetAttribute("WalletBal")) or 0
    local price = tonumber(meta.price) or 0
    if wallet < price then
        return false, "เงินไม่พอ (฿" .. wallet .. "/฿" .. price .. ")"
    end
    if not CFG.AutoBuy then
        return false, "ปิด Auto ซื้อของ"
    end
    local _, hum0, hrp0 = getCharParts()
    if not (hum0 and hrp0) then return false, "ไม่พบตัวละคร" end
    local returnPos = hrp0.Position

    local info = getShopPoint(shopId)
    if not (info and info.prompt and info.part) then
        -- shop prompts are streamed out when far away: travel closer, then look again
        local pv = shopRootPivot()
        if pv and (pv - hrp0.Position).Magnitude > 100 then
            log("shop point %s not streamed; travelling toward shop (%d studs)", tostring(shopId), math.floor((pv - hrp0.Position).Magnitude))
            travelToward(pv, 300)
            for _ = 1, 6 do
                safeSpotCache["point_" .. shopId] = nil
                info = getShopPoint(shopId)
                if info and info.prompt and info.part then break end
                pcall(function() LP:RequestStreamAroundAsync(pv, 3) end)
                task.wait(0.7)
            end
        end
        if not (info and info.prompt and info.part) then
            local _, hb, rb = getCharParts()
            if hb and rb and (rb.Position - returnPos).Magnitude > 120 then
                STATS.SurvivalMsg = "ไม่พบจุดขาย • เดินกลับ"
                travelToward(returnPos, 300)
            end
            return false, "ไม่พบจุดขาย " .. shopId
        end
    end
    shopId = info.id or shopId -- the buy point id actually found on this map version
    local _, hum1, hrp1 = getCharParts()
    if not (hum1 and hrp1) then return false, "ไม่พบตัวละคร" end
    hrp0 = hrp1
    local maxDist = info.prompt.MaxActivationDistance or 6
    local needWalk = (info.part.Position - hrp0.Position).Magnitude > (maxDist - 1.2)
    local okRun, okBuy, msg = pcall(function()
        if needWalk then
            STATS.SurvivalMsg = "เดินไปซื้อ " .. tostring(meta.th or itemId)
            log("walking to shop (%s) dist=%d", tostring(shopId), math.floor((info.part.Position - hrp0.Position).Magnitude))
            local spots = collectSpotsAround(info.part.Position, hrp0.Position)
            local reached = walkToSpots(spots, 60)
            if not reached then
                return false, "เดินไปร้านไม่สำเร็จ"
            end
        end
        local _, h2, r2 = getCharParts()
        if not (h2 and r2) then return false, "ตัวละครหาย" end
        stopMoving(h2, r2)
        local dNow = (info.part.Position - r2.Position).Magnitude
        if dNow > maxDist + 0.5 then
            local closer = collectSpotsAround(info.part.Position, r2.Position)
            walkToSpots(closer, 12)
            local _, h2b, r2b = getCharParts()
            h2, r2 = h2b, r2b
            if not (h2 and r2) then return false, "ตัวละครหาย" end
            stopMoving(h2, r2)
        end
        -- open the shop with its ProximityPrompt first, then buy
        firePrompt(info.prompt)
        task.wait(0.28)
        STATS.SurvivalMsg = "กำลังซื้อ " .. tostring(meta.th or itemId)
        -- buy `want` pieces in this one trip (stock up), stop on no money / full bag / failure
        local want = math.max(1, qty or 1)
        local gotN, outMsg = 0, nil
        for n = 1, want do
            if not alive() then break end
            local walNow = tonumber(LP:GetAttribute("WalletBal")) or 0
            if walNow < price then outMsg = outMsg or "à¹€à¸‡à¸´à¸™à¹„à¸¡à¹ˆà¸žà¸­"; break end
            local bagTotal = 0
            for _, c in pairs(parseBag()) do bagTotal = bagTotal + c end
            if bagTotal >= (tonumber(LP:GetAttribute("SurvivalBagCap")) or 10) then outMsg = outMsg or "à¸à¸£à¸°à¹€à¸›à¹‹à¸²à¹€à¸•à¹‡à¸¡"; break end
            local beforeN = parseBag()[itemId] or 0
            STATS.SurvivalMsg = string.format("à¸‹à¸·à¹‰à¸­ %s (%d/%d)", tostring(meta.th or itemId), n, want)
            local res = invokeAction({ op = "buy", point = shopId, item = itemId })
            local ok1 = res.ok == true
            if not ok1 then
                task.wait(0.2)
                firePrompt(info.prompt)
                task.wait(0.3)
                res = invokeAction({ op = "buy", point = shopId, item = itemId })
                ok1 = res.ok == true
            end
            outMsg = res.msg
            if not ok1 then
                log("buy failed %s: %s", tostring(itemId), tostring(outMsg))
                break
            end
            gotN = gotN + 1
            STATS.Buy = STATS.Buy + 1
            local t0 = os.clock()
            while alive() and os.clock() - t0 < 1.2 do
                if (parseBag()[itemId] or 0) > beforeN then break end
                task.wait(0.08)
            end
            log("bought %s (%s) wallet=%s", tostring(itemId), tostring(outMsg), tostring(LP:GetAttribute("WalletBal")))
        end
        local bought = gotN > 0
        -- walk back to where the trip started (skipped while a multi-shop trip is going on;
        -- the duty task then walks us back to the duty book in one go)
        local _, h3, r3 = getCharParts()
        if not noReturn then
            if h3 and r3 and (r3.Position - returnPos).Magnitude > 150 then
                STATS.SurvivalMsg = "เดินกลับจุดเดิม"
                travelToward(returnPos, 300)
                _, h3, r3 = getCharParts()
            end
            if h3 and r3 and (r3.Position - returnPos).Magnitude > 2.5 then
                STATS.SurvivalMsg = bought and ("เดินกลับ (ซื้อ " .. tostring(meta.th or itemId) .. ")") or "เดินกลับ"
                walkToSpots({ { pos = returnPos } }, 60)
            end
        end
        if bought then
            STATS.SurvivalMsg = "ซื้อ " .. tostring(meta.th or itemId)
            return true, outMsg
        end
        return false, (outMsg ~= nil and outMsg ~= "" and tostring(outMsg) or "ซื้อไม่สำเร็จ")
    end)
    if not okRun then
        local _, h4, r4 = getCharParts(); stopMoving(h4, r4)
        log("tryBuy error: %s", tostring(okBuy))
        return false, "error: " .. tostring(okBuy)
    end
    return okBuy, msg
end

--// ---- auto survival: eat / drink <= threshold, bag first then buy ----
task.spawn(function()
    while alive() do
        local ok, err = pcall(function()
            local edge = effectiveEdge()
            local hard = CFG.EatAt or 10
            local h, t = getSurvivalLevels()
            local needFood, needDrink = h <= edge, t <= edge
            survivalHold = false

            if not CFG.AutoEat then
                STATS.SurvivalMsg = "ปิด"
                return
            end
            if not needFood and not needDrink then
                survivalHold = false
                if LP:GetAttribute("SurvivalEating") then
                    STATS.SurvivalMsg = "กำลังกิน/ดื่ม..."
                elseif os.clock() >= survivalPausedUntil then
                    STATS.SurvivalMsg = "ปกติ"
                end

                -- stock up: when only RestockAt (1) piece is left, walk to the shop and
                -- buy back up to StockTo (3). Only between duties, never while busy.
                if CFG.StockUp and CFG.AutoBuy and not LP:GetAttribute("SurvivalEating")
                    and not (outfitHold or dutyHold or walkBusy)
                    and os.clock() >= survivalPausedUntil and os.clock() >= nextRestockAt then
                    local _, dutyR = getDutyUI()
                    if not (dutyR and dutyR.Visible) then
                        local counts = parseBag()
                        local stockTo = CFG.StockTo or 3
                        local low = CFG.RestockAt or 1
                        local jobs = {}
                        if (counts[BUY_DRINK_ID] or 0) <= low then
                            jobs[#jobs + 1] = { BUY_DRINK_ID, BUY_DRINK_SHOP, stockTo - (counts[BUY_DRINK_ID] or 0) }
                        end
                        if (counts[BUY_FOOD_ID] or 0) <= low then
                            jobs[#jobs + 1] = { BUY_FOOD_ID, BUY_FOOD_SHOP, stockTo - (counts[BUY_FOOD_ID] or 0) }
                        end
                        if #jobs > 0 then
                            survivalHold = true
                            local allOk = true
                            for _, j in ipairs(jobs) do
                                if not alive() then break end
                                local okb, msg = tryBuy(j[1], j[2], j[3], true)
                                if not okb then
                                    allOk = false
                                    STATS.SurvivalMsg = "ตุนของไม่สำเร็จ: " .. tostring(msg)
                                end
                            end
                            survivalHold = false
                            nextRestockAt = os.clock() + (allOk and 5 or 60)
                            if allOk then STATS.SurvivalMsg = "ตุนของแล้ว" end
                        end
                    end
                end
                return
            end

            local _, duty = getDutyUI()
            if duty and duty.Visible then
                survivalHold = false
                STATS.SurvivalMsg = "รอออกเวร (ห้ามกินระหว่างเวร)"
                return
            end

            if LP:GetAttribute("SurvivalEating") then
                survivalHold = true
                STATS.SurvivalMsg = "กำลังกิน/ดื่ม..."
                return
            end

            if outfitHold or dutyHold or walkBusy then
                if dutyHold then
                    STATS.SurvivalMsg = "กำลังไปเข้าเวร"
                elseif outfitHold then
                    STATS.SurvivalMsg = "รอใส่ชุด"
                else
                    STATS.SurvivalMsg = "รอเดินทาง"
                end
                return
            end

            if os.clock() < survivalPausedUntil then
                return
            end

            survivalHold = true
            local counts = parseBag()
            local bottle = tonumber(LP:GetAttribute("SurvivalBottle")) or 0
            local wantDrink
            if needFood and needDrink then
                wantDrink = t <= h
            else
                wantDrink = needDrink
            end

            if wantDrink then
                local itemId, kind, shopId
                if bottle > 0 then
                    itemId, kind = "bottle_basic", "use"
                else
                    local bagItem = pickBagItem(BAG_DRINK, counts)
                    if bagItem then
                        itemId, kind = bagItem, "use"
                    else
                        itemId, shopId, kind = BUY_DRINK_ID, BUY_DRINK_SHOP, "buy"
                    end
                end

                if kind == "buy" and t > hard then
                    survivalHold = false
                    survivalPausedUntil = os.clock() + 5
                    STATS.SurvivalMsg = "ไม่มีน้ำในกระเป๋า (ซื้อเมื่อ ≤ " .. hard .. "%)"
                elseif kind == "buy" then
                    local okb, msg = tryBuy(itemId, shopId, stockQty(), true)
                    if not okb then
                        survivalHold = false
                        survivalPausedUntil = os.clock() + 8
                        STATS.SurvivalMsg = "ซื้อน้ำไม่สำเร็จ: " .. tostring(msg)
                    end
                else
                    local oku, msg = tryUse(itemId, "drink")
                    if not oku then
                        survivalHold = false
                        survivalPausedUntil = os.clock() + 6
                        STATS.SurvivalMsg = "ดื่มไม่สำเร็จ: " .. (msg ~= "" and msg or itemId)
                    end
                end
            else
                local bagItem = pickBagItem(BAG_FOOD, counts)
                if bagItem then
                    local oku, msg = tryUse(bagItem, "eat")
                    if not oku then
                        survivalHold = false
                        survivalPausedUntil = os.clock() + 6
                        STATS.SurvivalMsg = "กินไม่สำเร็จ: " .. (msg ~= "" and msg or bagItem)
                    end
                elseif h > hard then
                    survivalHold = false
                    survivalPausedUntil = os.clock() + 5
                    STATS.SurvivalMsg = "ไม่มีอาหารในกระเป๋า (ซื้อเมื่อ ≤ " .. hard .. "%)"
                else
                    local okb, msg = tryBuy(BUY_FOOD_ID, BUY_FOOD_SHOP, stockQty(), true)
                    if not okb then
                        survivalHold = false
                        survivalPausedUntil = os.clock() + 8
                        STATS.SurvivalMsg = "ซื้อข้าวไม่สำเร็จ: " .. tostring(msg)
                    end
                end
            end
        end)
        if not ok then
            survivalHold = false
            survivalPausedUntil = os.clock() + 5
            STATS.SurvivalMsg = "error: " .. tostring(err)
        end
        task.wait(0.15)
    end
end)

--// ---- auto outfit: wear saved slot 1 if not already dressed --------
--// the game may still be loading (character/appearance/stats not ready): wait for it,
--// and start over whenever we respawn
local function gameReady()
    local ch = LP.Character
    if not ch then return false end
    if os.clock() - X.bornAt > 45 then return true end -- never block forever
    if os.clock() - X.bornAt < 4 then return false end  -- let the spawn settle
    return LP:GetAttribute("JoinAreaReady") == true
        and ch:GetAttribute("AppearanceReady") == true
        and LP:GetAttribute("StatsLoaded") == true
end
do
    local conn = LP.CharacterAdded:Connect(function()
        X.bornAt = os.clock()
        X.outfitFails = 0
        nextOutfitTryAt = 0
        savedOutfitCache = nil
        savedOutfitCacheAt = 0
        wardrobeCache = {}
        wardrobeCacheAt = 0
        outfitReady = false
    end)
    CLEANUP[#CLEANUP + 1] = function() conn:Disconnect() end
end

task.spawn(function()
    while alive() do
        local ok, err = pcall(function()
            if not CFG.AutoOutfit then
                outfitHold = false
                outfitMsg = "ปิด"
                outfitReady = true
                return
            end
            local ch0, hum0, hrp0 = getCharParts()
            if not (ch0 and hum0 and hrp0) then return end
            if not gameReady() then
                outfitMsg = "รอเกมโหลด..."
                return
            end

            -- fast path: cached slot ids already match what we wear
            if savedOutfitCache
                and outfitMatches(ch0:GetAttribute("WardrobeOutfit"), savedOutfitCache.ids) then
                outfitMsg = "ใส่ชุดแล้ว"
                outfitReady = true
                nextOutfitTryAt = os.clock() + 1.5
                return
            end

            local _, duty = getDutyUI()
            if duty and duty.Visible then
                outfitMsg = "รอออกเวร"
                return
            end
            if dutyHold or survivalHold or LP:GetAttribute("SurvivalEating")
                or (CFG.AutoEat and survivalNeeded()) or walkBusy then
                return
            end
            if os.clock() < nextOutfitTryAt then return end

            outfitHold = true
            local okRun, action, detail = pcall(function()
                local ids, Wear = getSavedOutfitSlot1()
                if not (ids and Wear) then return "fail", "ยังไม่มีชุดในช่อง 1" end
                local chNow = LP.Character
                if chNow and outfitMatches(chNow:GetAttribute("WardrobeOutfit"), ids) then
                    return "already", "ใส่ชุดแล้ว"
                end
                local target = findNearestWardrobe()
                if not target and X.mem.wardrobe then
                    -- locker not streamed in (far away): go to where we saw it last time
                    local m = X.mem.wardrobe
                    local mpos = Vector3.new(m.x, m.y, m.z)
                    local _, hq, rq = getCharParts()
                    if hq and rq and (mpos - rq.Position).Magnitude > 100 then
                        outfitMsg = "เดินไปหาตู้เสื้อผ้า (ไกล)"
                        travelToward(mpos, 300)
                    end
                    for _ = 1, 6 do
                        wardrobeCache = {}
                        wardrobeCacheAt = 0
                        target = findNearestWardrobe()
                        if target then break end
                        pcall(function() LP:RequestStreamAroundAsync(mpos, 3) end)
                        task.wait(0.7)
                    end
                end
                if not target then return "fail", "ไม่พบตู้เสื้อผ้า" end
                do -- remember where the locker is
                    local wp = target.part.Position
                    local m = X.mem.wardrobe
                    if not m or (Vector3.new(m.x, m.y, m.z) - wp).Magnitude > 5 then
                        X.mem.wardrobe = { x = wp.X, y = wp.Y, z = wp.Z }
                        X.save()
                    end
                end
                local _, hum, hrp = getCharParts()
                if not (hum and hrp) then return "fail", "ไม่พบตัวละคร" end
                local returnPos = hrp.Position
                local maxDist = target.prompt.MaxActivationDistance or 5
                local needWalk = (target.part.Position - hrp.Position).Magnitude > (maxDist - 1.3)
                outfitMsg = "กำลังไปใส่ชุด"
                if needWalk then
                    log("walking to locker dist=%d", math.floor((target.part.Position - hrp.Position).Magnitude))
                    if (target.part.Position - hrp.Position).Magnitude > 150 then
                        travelToward(target.part.Position, 300)
                    end
                    local spots = collectSpotsAround(target.part.Position, hrp.Position)
                    local reached = walkToSpots(spots, 90)
                    if not reached then
                        local _, hb, rb = getCharParts()
                        if hb and rb and (rb.Position - returnPos).Magnitude > 150 then
                            travelToward(returnPos, 300)
                            _, hb, rb = getCharParts()
                        end
                        if hb and rb and (rb.Position - returnPos).Magnitude > 2.5 then
                            walkToSpots({ { pos = returnPos } }, 90)
                        end
                        return "fail", "ไปตู้เสื้อผ้าไม่สำเร็จ"
                    end
                end
                local _, h2, r2 = getCharParts()
                if not (h2 and r2) then return "fail", "ตัวละครหาย" end
                stopMoving(h2, r2)
                local worn = false
                for _ = 1, 3 do -- the server may ignore the first try while still loading
                    pcall(function() Wear:FireServer(ids, target.prompt) end)
                    local t0 = os.clock()
                    while alive() and os.clock() - t0 < 3 do
                        local ch2 = LP.Character
                        if ch2 and outfitMatches(ch2:GetAttribute("WardrobeOutfit"), ids) then
                            worn = true
                            break
                        end
                        task.wait(0.12)
                    end
                    if worn or not alive() then break end
                    task.wait(0.6)
                end
                do
                    local _, h3, r3 = getCharParts()
                    if h3 and r3 and (r3.Position - returnPos).Magnitude > 150 then
                        outfitMsg = "เดินกลับจุดเดิม"
                        travelToward(returnPos, 300)
                        _, h3, r3 = getCharParts()
                    end
                    if needWalk and h3 and r3 and (r3.Position - returnPos).Magnitude > 2.5 then
                        outfitMsg = worn and "เดินกลับ (ใส่ชุดแล้ว)" or "เดินกลับ"
                        walkToSpots({ { pos = returnPos } }, 90)
                    end
                end
                if worn then
                    STATS.Outfit = STATS.Outfit + 1
                    log("wore saved outfit slot 1 (%d items)", #ids)
                    return "ok", "ใส่ชุดช่อง 1 แล้ว"
                end
                return "fail", "ใส่ชุดไม่สำเร็จ"
            end)
            outfitHold = false
            outfitReady = true
            if not okRun then
                outfitMsg = "error: " .. tostring(action)
                nextOutfitTryAt = os.clock() + 10
                log("outfit error: %s", tostring(action))
            elseif action == "ok" then
                outfitMsg = detail or "ใส่ชุดช่อง 1 แล้ว"
                nextOutfitTryAt = os.clock() + 3
                X.outfitFails = 0
            elseif action == "already" then
                outfitMsg = detail or "ใส่ชุดแล้ว"
                nextOutfitTryAt = os.clock() + 2
                X.outfitFails = 0
            else
                -- back off a little more after each failure (5s, 10s, 20s, 30s max), then keep trying
                X.outfitFails = X.outfitFails + 1
                local wait = math.min(30, 5 * 2 ^ (X.outfitFails - 1))
                outfitMsg = string.format("%s (ลองใหม่ใน %ds)", detail or "ใส่ชุดไม่สำเร็จ", wait)
                nextOutfitTryAt = os.clock() + wait
                log("outfit failed (#%d): %s", X.outfitFails, tostring(detail))
            end
        end)
        if not ok then
            outfitHold = false
            outfitReady = true
            outfitMsg = "error: " .. tostring(err)
            nextOutfitTryAt = os.clock() + 10
        end
        task.wait(0.3)
    end
end)

--// ---- auto duty: walk to the duty book and sign in when off duty -----
task.spawn(function()
    while alive() do
        local ok, err = pcall(function()
            if not CFG.AutoDuty then
                dutyMsg = "ปิด"
                return
            end
            local _, duty = getDutyUI()
            if duty and duty.Visible then
                dutyMsg = "กำลังเข้าเวร"
                return -- already on duty
            end

            -- give outfit / survival priority during the off-duty gap
            if outfitHold or walkBusy then return end
            if CFG.AutoOutfit then
                if not outfitReady then return end
                local chO = LP.Character
                if savedOutfitCache and chO
                    and not outfitMatches(chO:GetAttribute("WardrobeOutfit"), savedOutfitCache.ids)
                    and os.clock() >= nextOutfitTryAt then
                    return
                end
            end
            if CFG.AutoEat then
                local paused = os.clock() < survivalPausedUntil
                if not paused and (survivalHold or survivalNeeded() or LP:GetAttribute("SurvivalEating")) then
                    return
                end
            end
            if os.clock() < nextDutyWalkAt then return end

            local prompt = findDutyPrompt()
            if not (prompt and prompt.Enabled) then return end
            if prompt.ActionText == "ออกเวร" then return end -- never sign out by mistake

            local dist = promptDistance(prompt)
            local maxDist = prompt.MaxActivationDistance or 8

            -- already within reach: just sign in
            if dist and dist <= maxDist - 0.5 then
                if os.clock() < nextSignAt then return end
                nextSignAt = os.clock() + 2.5
                firePrompt(prompt)
                STATS.Sign = STATS.Sign + 1
                dutyMsg = "ลงชื่อแล้ว"
                local t1 = os.clock()
                while alive() and os.clock() - t1 < 2.5 do
                    local _, du1 = getDutyUI()
                    if du1 and du1.Visible then
                        dutyHold = true
                        dutyMsg = "เดินออกจากโต๊ะ"
                        local okS, eS = pcall(stepOffDesk, promptBasePart(prompt))
                        if not okS then log("step off error: %s", tostring(eS)) end
                        dutyHold = false
                        dutyMsg = "ลงชื่อแล้ว"
                        break
                    end
                    task.wait(0.1)
                end
                return
            end

            local part = promptBasePart(prompt)
            local _, hum, hrp = getCharParts()
            if not (part and hum and hrp) then return end

            dutyHold = true
            dutyMsg = "เดินไปลงชื่อ"
            STATS.DutyWalking = true
            log("walking to duty book dist=%d", math.floor((part.Position - hrp.Position).Magnitude))
            local okWalk, wErr = pcall(function()
                -- far away (e.g. after a shopping trip): hop across the streamed map first
                if (part.Position - hrp.Position).Magnitude > 150 then
                    dutyMsg = "เดินกลับไปสมุดเวร (ไกล)"
                    travelToward(part.Position, 300)
                    local _, hX, rX = getCharParts()
                    if not (hX and rX) then return end
                    hrp = rX
                end
                local spots = collectSpotsAround(part.Position, hrp.Position)
                local reached = walkToSpots(spots, 150)
                if not reached then
                    dutyMsg = "ไปสมุดเวรไม่สำเร็จ"
                    nextDutyWalkAt = os.clock() + 4
                    log("walk to duty book failed")
                    return
                end
                local _, h2, r2 = getCharParts()
                if not (h2 and r2) then return end
                stopMoving(h2, r2)
                local d2 = promptDistance(prompt)
                if not (d2 and d2 <= maxDist - 0.5) then
                    walkToSpots(collectSpotsAround(part.Position, r2.Position), 12)
                    local _, h2b, r2b = getCharParts()
                    if h2b and r2b then stopMoving(h2b, r2b) end
                    d2 = promptDistance(prompt)
                end
                if d2 and d2 <= maxDist + 1.5 then
                    firePrompt(prompt)
                    STATS.Sign = STATS.Sign + 1
                    local t0 = os.clock()
                    local signed = false
                    while alive() and os.clock() - t0 < 2.5 do
                        local _, du = getDutyUI()
                        if (du and du.Visible) or prompt.ActionText == "ออกเวร" then
                            signed = true
                            break
                        end
                        task.wait(0.1)
                    end
                    if signed then
                        dutyMsg = "เดินออกจากโต๊ะ"
                        nextSignAt = os.clock() + 2.5
                        log("signed in at duty book")
                        local okS, eS = pcall(stepOffDesk, part)
                        if not okS then log("step off error: %s", tostring(eS)) end
                        dutyMsg = "ลงชื่อแล้ว"
                    else
                        dutyMsg = "ลงชื่อไม่สำเร็จ"
                        nextDutyWalkAt = os.clock() + 1.5
                    end
                else
                    dutyMsg = "อยู่ไกลสมุดเวร"
                    nextDutyWalkAt = os.clock() + 1.5
                end
            end)
            dutyHold = false
            STATS.DutyWalking = false
            if not okWalk then
                dutyMsg = "error: " .. tostring(wErr)
                nextDutyWalkAt = os.clock() + 4
                log("duty walk error: %s", tostring(wErr))
            end
        end)
        if not ok then
            dutyHold = false
            STATS.DutyWalking = false
            log("auto duty error: %s", tostring(err))
        end
        task.wait(0.35)
    end
end)

--// ---- on duty: now and then move to another random spot near the book ---
--// (standing on one tile for the whole shift looks like a bot). Safety: if a shift
--// ends early right after we moved, the game punishes leaving the post -> stop wandering.
task.spawn(function()
    local nextAt = os.clock() + math.random(30, 80)
    local wasOn, lastLeft, lastMoveAt = false, 0, -100
    while alive() do
        task.wait(1)
        pcall(function()
            local _, duty, still = getDutyUI()
            local onDuty = duty and duty.Visible and true or false
            if onDuty then
                local t = getDutyLabels(duty)
                local mm, ss = t:match("(%d+):(%d%d)")
                if mm then lastLeft = tonumber(mm) * 60 + tonumber(ss) end
            end
            if wasOn and not onDuty and lastLeft > 30 and os.clock() - lastMoveAt < 40 and CFG.Wander then
                CFG.Wander = false
                X.save()
                log("shift ended early right after moving (%ds left) - wandering turned off", lastLeft)
            end
            wasOn = onDuty

            if not (CFG.StepAway and CFG.Wander and onDuty) then
                if not onDuty then nextAt = os.clock() + math.random(40, 90) end
                return
            end
            if os.clock() < nextAt then return end
            if dutyHold or outfitHold or walkBusy or survivalHold then return end
            if still and still.Visible then return end
            local prompt = findDutyPrompt()
            local part = prompt and promptBasePart(prompt)
            if not part then return end

            dutyHold = true
            dutyMsg = "เดินเปลี่ยนที่ยืน"
            lastMoveAt = os.clock()
            local okS, eS = pcall(stepOffDesk, part)
            if not okS then log("wander error: %s", tostring(eS)) end
            lastMoveAt = os.clock()
            dutyHold = false
            dutyMsg = "กำลังเข้าเวร"
            nextAt = os.clock() + math.random(60, 180)
        end)
    end
end)

--// ---- auto click "อยู่" on the idle check -----------------------------
task.spawn(function()
    while alive() do
        pcall(function()
            local _, _, still, btn = getDutyUI()
            if CFG.AutoStill and still and still.Visible and btn then
                if stillPendingAt == 0 then
                    local d = CFG.StillDelayMin + math.random() * math.max(0, CFG.StillDelayMax - CFG.StillDelayMin)
                    stillPendingAt = os.clock() + d
                end
                if os.clock() >= stillPendingAt and os.clock() - lastStillClickAt >= 1.0 then
                    clickButton(btn)
                    STATS.Still = STATS.Still + 1
                    lastStillClickAt = os.clock()
                    stillPendingAt = os.clock() + 1.2 -- retry if popup still there
                end
            else
                stillPendingAt = 0
            end
        end)
        task.wait(0.08)
    end
end)

--// ---- Roblox anti-AFK (prevent 20-minute idle kick) -------------------
local idledConn = LP.Idled:Connect(function()
    if not CFG.AntiAfk then return end
    STATS.Afk = STATS.Afk + 1
    pcall(function()
        VU:Button2Down(Vector2.new(0, 0), WS.CurrentCamera.CFrame)
        task.wait(1)
        VU:Button2Up(Vector2.new(0, 0), WS.CurrentCamera.CFrame)
    end)
end)
CLEANUP[#CLEANUP + 1] = function() idledConn:Disconnect() end

--// ---- rank forecast (next rank / EXP needed / time left) --------------
--// EXP source : LP attribute "Exp", rank = "MainRank"
--// thresholds : ReplicatedStorage.ExpRules.THRESHOLD[nextRank]
--// income     : LP attribute "ExpHistory" (JSON list, newest first) - duty pays
--//              +5 about every 10 minutes while on duty
local HttpService = game:GetService("HttpService")
local ExpRules, InsigniaMod = nil, nil
pcall(function()
    local m = RS:FindFirstChild("ExpRules") or RS:WaitForChild("ExpRules", 5)
    if m then ExpRules = require(m) end
end)
pcall(function()
    local w = RS:FindFirstChild("Wardrobe")
    local m = w and w:FindFirstChild("Insignia")
    if m then InsigniaMod = require(m) end
end)

local expHistCache = { raw = nil, list = {} }
local function getExpHistory()
    local raw = LP:GetAttribute("ExpHistory")
    if type(raw) ~= "string" then return {} end
    if raw ~= expHistCache.raw then
        local ok, res = pcall(function() return HttpService:JSONDecode(raw) end)
        expHistCache.raw = raw
        expHistCache.list = (ok and type(res) == "table") and res or {}
    end
    return expHistCache.list
end

local function rankShort(rank)
    local branch = LP:GetAttribute("NT_Branch") or LP:GetAttribute("EnlistBranch") or "RTAF"
    local t = InsigniaMod and InsigniaMod.RANK_SHORT and InsigniaMod.RANK_SHORT[rank]
    return (t and (t[branch] or t.RTAF)) or ("ยศ " .. tostring(rank))
end

local function fmtHM(sec)
    local mins = math.ceil(math.max(0, sec) / 60)
    return string.format("%02d:%02d", math.floor(mins / 60), mins % 60)
end

--// returns { cur, nxt, exp, need, left, payouts, secs, how } or { maxed = true, cur = ... }
local function computeForecast()
    if not ExpRules then return nil end
    local rank = tonumber(LP:GetAttribute("MainRank")) or tonumber(LP:GetAttribute("RealRank"))
    if not rank then return nil end
    local exp = tonumber(LP:GetAttribute("Exp")) or 0
    local okN, nxt = pcall(ExpRules.nextRank, rank)
    nxt = okN and tonumber(nxt) or nil
    local need = nxt and ExpRules.THRESHOLD and ExpRules.THRESHOLD[nxt]
    if not (nxt and nxt > rank and need) then
        return { maxed = true, cur = rankShort(rank), exp = exp }
    end
    local how = ExpRules.HOW and ExpRules.HOW[nxt]
    local f = { cur = rankShort(rank), nxt = rankShort(nxt), exp = exp, need = need,
        left = math.max(0, need - exp), kind = how and how.kind, how = how and how.line }

    -- income per duty payout + interval, from recent history
    local amt, interval, lastAt = 5, 600, nil
    local games = {}
    for _, e in ipairs(getExpHistory()) do
        if type(e) == "table" and e.k == "game" and tonumber(e.a) and tonumber(e.at) then
            games[#games + 1] = e
        end
    end
    if #games >= 1 then
        amt = tonumber(games[1].a) or amt
        lastAt = tonumber(games[1].at)
    end
    if #games >= 2 then
        local diffs = {}
        for k = 1, #games - 1 do
            local d = (tonumber(games[k].at) or 0) - (tonumber(games[k + 1].at) or 0)
            if d > 60 and d < 3600 then diffs[#diffs + 1] = d end
        end
        table.sort(diffs)
        if #diffs > 0 then interval = diffs[math.ceil(#diffs / 2)] end
    end
    if amt <= 0 then amt = 5 end
    f.amt, f.interval = amt, interval
    if f.left <= 0 then
        f.payouts, f.secs = 0, 0
        return f
    end
    f.payouts = math.ceil(f.left / amt)
    local now = WS:GetServerTimeNow()
    local untilNext = interval
    if lastAt then
        untilNext = lastAt + interval - now
        -- missed payouts (off duty): next one comes a full interval after duty resumes
        if untilNext < -120 or untilNext > interval then
            untilNext = interval
        elseif untilNext < 0 then
            untilNext = 0 -- payout due any second
        end
    end
    f.secs = untilNext + (f.payouts - 1) * interval
    return f
end

--// ---- GUI panel -------------------------------------------------------
pcall(function()
    local old = PG:FindFirstChild("PawSoldiersUI")
    if old then old:Destroy() end
end)

local FONT = Font.fromName("Sarabun")
local FONT_BOLD = FONT
pcall(function() FONT_BOLD = Font.fromName("Sarabun", Enum.FontWeight.Bold) end)

local ACCENT      = Color3.fromRGB(72, 226, 158)
local ACCENT_SOFT = Color3.fromRGB(32, 76, 58)
local TEXT_MAIN   = Color3.fromRGB(244, 248, 253)
local TEXT_SUB    = Color3.fromRGB(164, 176, 198)
local SURFACE     = Color3.fromRGB(255, 255, 255)

local gui = Instance.new("ScreenGui")
gui.Name = "PawSoldiersUI"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.DisplayOrder = 999
gui.Parent = PG
CLEANUP[#CLEANUP + 1] = function() pcall(function() gui:Destroy() end) end

-- soft shadow behind the card
local shadow = Instance.new("Frame")
shadow.Name = "PanelShadow"
shadow.Size = UDim2.new(0, 376, 0, 570)
shadow.Position = UDim2.new(0, 24, 0, 76)
shadow.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
shadow.BackgroundTransparency = 0.55
shadow.BorderSizePixel = 0
shadow.ZIndex = 0
shadow.Parent = gui
local shCorner = Instance.new("UICorner")
shCorner.CornerRadius = UDim.new(0, 20)
shCorner.Parent = shadow

local panel = Instance.new("Frame")
panel.Name = "Panel"
panel.Size = UDim2.new(0, 376, 0, 570)
panel.Position = UDim2.new(0, 24, 0, 68)
panel.BackgroundColor3 = Color3.fromRGB(16, 19, 29)
panel.BackgroundTransparency = 0.02
panel.BorderSizePixel = 0
panel.Active = true
panel.ZIndex = 1
panel.Parent = gui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 20)
corner.Parent = panel

local stroke = Instance.new("UIStroke")
stroke.Color = Color3.fromRGB(255, 255, 255)
stroke.Transparency = 0.9
stroke.Thickness = 1
stroke.Parent = panel

local panelGrad = Instance.new("UIGradient")
panelGrad.Rotation = 90
panelGrad.Color = ColorSequence.new({
    ColorSequenceKeypoint.new(0, Color3.fromRGB(27, 32, 47)),
    ColorSequenceKeypoint.new(1, Color3.fromRGB(13, 16, 25)),
})
panelGrad.Parent = panel

-- header
local header = Instance.new("Frame")
header.Name = "Header"
header.Size = UDim2.new(1, 0, 0, 62)
header.BackgroundTransparency = 1
header.Active = true
header.Parent = panel

local badge = Instance.new("Frame")
badge.Name = "Badge"
badge.Position = UDim2.new(0, 16, 0, 14)
badge.Size = UDim2.new(0, 34, 0, 34)
badge.BackgroundColor3 = ACCENT
badge.BorderSizePixel = 0
badge.Parent = header
local badgeCorner = Instance.new("UICorner")
badgeCorner.CornerRadius = UDim.new(0, 11)
badgeCorner.Parent = badge
local badgeGrad = Instance.new("UIGradient")
badgeGrad.Rotation = 45
badgeGrad.Color = ColorSequence.new({
    ColorSequenceKeypoint.new(0, Color3.fromRGB(112, 248, 190)),
    ColorSequenceKeypoint.new(1, Color3.fromRGB(38, 176, 140)),
})
badgeGrad.Parent = badge
local badgeStroke = Instance.new("UIStroke")
badgeStroke.Color = Color3.fromRGB(255, 255, 255)
badgeStroke.Transparency = 0.7
badgeStroke.Thickness = 1
badgeStroke.Parent = badge

local badgeText = Instance.new("TextLabel")
badgeText.BackgroundTransparency = 1
badgeText.Size = UDim2.fromScale(1, 1)
badgeText.FontFace = FONT_BOLD
badgeText.TextSize = 17
badgeText.TextColor3 = Color3.fromRGB(9, 32, 24)
badgeText.Text = "P"
badgeText.Parent = badge

local title = Instance.new("TextLabel")
title.BackgroundTransparency = 1
title.Position = UDim2.new(0, 60, 0, 11)
title.Size = UDim2.new(0, 180, 0, 22)
title.FontFace = FONT_BOLD
title.TextSize = 17
title.TextColor3 = TEXT_MAIN
title.TextXAlignment = Enum.TextXAlignment.Left
title.Text = "PawSHOP"
title.Parent = header

local subtitle = Instance.new("TextLabel")
subtitle.BackgroundTransparency = 1
subtitle.Position = UDim2.new(0, 60, 0, 33)
subtitle.Size = UDim2.new(0, 210, 0, 15)
subtitle.FontFace = FONT
subtitle.TextSize = 10
subtitle.TextColor3 = TEXT_SUB
subtitle.TextXAlignment = Enum.TextXAlignment.Left
subtitle.Text = "SOLDIERS  •  MAIN GATE DUTY"
subtitle.Parent = header

local hint = Instance.new("TextLabel")
hint.BackgroundColor3 = SURFACE
hint.BackgroundTransparency = 0.9
hint.Position = UDim2.new(1, -78, 0, 20)
hint.Size = UDim2.new(0, 62, 0, 22)
hint.FontFace = FONT
hint.TextSize = 10
hint.TextColor3 = TEXT_SUB
hint.Text = "RShift"
hint.Parent = header
local hintCorner = Instance.new("UICorner")
hintCorner.CornerRadius = UDim.new(0, 7)
hintCorner.Parent = hint
local hintStroke = Instance.new("UIStroke")
hintStroke.Color = SURFACE
hintStroke.Transparency = 0.86
hintStroke.Thickness = 1
hintStroke.Parent = hint

-- drag panel by header
do
    local dragging, dragStart, startPos = false, nil, nil
    header.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragStart = input.Position
            startPos = panel.Position
            input.Changed:Connect(function()
                if input.UserInputState == Enum.UserInputState.End then dragging = false end
            end)
        end
    end)
    local conn = UIS.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
            local delta = input.Position - dragStart
            panel.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
            shadow.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y + 8)
        end
    end)
    CLEANUP[#CLEANUP + 1] = function() conn:Disconnect() end
end

(function()
-- ===== layout helpers ====================================================
local function makeCard(y, h)
    local f = Instance.new("Frame")
    f.Position = UDim2.new(0, 16, 0, y)
    f.Size = UDim2.new(1, -32, 0, h)
    f.BackgroundColor3 = SURFACE
    f.BackgroundTransparency = 0.95
    f.BorderSizePixel = 0
    f.Parent = panel
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 14)
    c.Parent = f
    local s = Instance.new("UIStroke")
    s.Color = SURFACE
    s.Transparency = 0.93
    s.Thickness = 1
    s.Parent = f
    return f
end

local function makeText(parent, x, y, w, h, size, bold, color, align)
    local l = Instance.new("TextLabel")
    l.BackgroundTransparency = 1
    l.Position = UDim2.new(0, x, 0, y)
    l.Size = UDim2.new(0, w, 0, h)
    l.FontFace = bold and FONT_BOLD or FONT
    l.TextSize = size
    l.TextColor3 = color or TEXT_MAIN
    l.TextXAlignment = align or Enum.TextXAlignment.Left
    l.TextYAlignment = Enum.TextYAlignment.Center
    l.TextTruncate = Enum.TextTruncate.AtEnd
    l.Text = ""
    l.Parent = parent
    return l
end

local function makeBar(parent, x, y, w, h)
    local track = Instance.new("Frame")
    track.Position = UDim2.new(0, x, 0, y)
    track.Size = UDim2.new(0, w, 0, h)
    track.BackgroundColor3 = SURFACE
    track.BackgroundTransparency = 0.88
    track.BorderSizePixel = 0
    track.Parent = parent
    local tc = Instance.new("UICorner")
    tc.CornerRadius = UDim.new(1, 0)
    tc.Parent = track
    local fill = Instance.new("Frame")
    fill.Size = UDim2.new(0, 0, 1, 0)
    fill.BackgroundColor3 = ACCENT
    fill.BorderSizePixel = 0
    fill.Parent = track
    local fc = Instance.new("UICorner")
    fc.CornerRadius = UDim.new(1, 0)
    fc.Parent = fill
    return fill
end

local INNER = 376 - 32 - 28 -- text width inside a card

-- ===== card 1: duty status ==============================================
local cardDuty = makeCard(70, 62)
local dutyBig = makeText(cardDuty, 14, 7, INNER, 26, 18, true, YELLOW)
local dutySub = makeText(cardDuty, 14, 34, INNER, 20, 13, false, TEXT_SUB)

-- ===== card 2: rank forecast ============================================
local cardRank = makeCard(140, 84)
local rankTitle = makeText(cardRank, 14, 6, 230, 22, 14, true, TEXT_MAIN)
local rankExp = makeText(cardRank, INNER - 96 + 14, 6, 96, 22, 14, true, BLUE, Enum.TextXAlignment.Right)
local rankFill = makeBar(cardRank, 14, 34, INNER, 9)
local rankSub = makeText(cardRank, 14, 48, INNER, 30, 12, false, TEXT_SUB)
rankSub.TextWrapped = true
rankSub.TextYAlignment = Enum.TextYAlignment.Top
rankSub.TextTruncate = Enum.TextTruncate.None

-- ===== card 3: body (hunger / thirst) ===================================
local cardBody = makeCard(232, 104)
local hungerName = makeText(cardBody, 14, 8, 40, 20, 13, true, TEXT_MAIN); hungerName.Text = "หิว"
local hungerFill = makeBar(cardBody, 56, 14, INNER - 56 - 46, 8)
local hungerPct = makeText(cardBody, INNER - 40 + 14, 8, 40, 20, 13, true, TEXT_MAIN, Enum.TextXAlignment.Right)
local thirstName = makeText(cardBody, 14, 34, 40, 20, 13, true, TEXT_MAIN); thirstName.Text = "น้ำ"
local thirstFill = makeBar(cardBody, 56, 40, INNER - 56 - 46, 8)
local thirstPct = makeText(cardBody, INNER - 40 + 14, 34, 40, 20, 13, true, TEXT_MAIN, Enum.TextXAlignment.Right)
local bodyMoney = makeText(cardBody, 14, 58, 96, 24, 18, true, Color3.fromRGB(255, 214, 90))
local bodyBag = makeText(cardBody, 100, 58, INNER - 86, 24, 12, false, TEXT_SUB, Enum.TextXAlignment.Right)
local bodyMsg = makeText(cardBody, 14, 82, INNER, 18, 12, false, TEXT_SUB)

-- ===== settings: compact toggles ========================================
local setHeading = Instance.new("TextLabel")
setHeading.BackgroundTransparency = 1
setHeading.Position = UDim2.new(0, 18, 0, 344)
setHeading.Size = UDim2.new(1, -36, 0, 15)
setHeading.FontFace = FONT_BOLD
setHeading.TextSize = 11
setHeading.TextColor3 = TEXT_SUB
setHeading.TextXAlignment = Enum.TextXAlignment.Left
setHeading.Text = "ตั้งค่า (แตะเพื่อเปิด/ปิด)"
setHeading.Parent = panel

local toggleRows = {}
local function makeToggle(x, y, w, labelText, keys)
    local key = keys[1]
    local tile = Instance.new("TextButton")
    tile.Name = "Toggle_" .. key
    tile.Position = UDim2.new(0, x, 0, y)
    tile.Size = UDim2.new(0, w, 0, 36)
    tile.BackgroundColor3 = SURFACE
    tile.BackgroundTransparency = 0.94
    tile.BorderSizePixel = 0
    tile.AutoButtonColor = false
    tile.Text = ""
    tile.Parent = panel
    local rc = Instance.new("UICorner")
    rc.CornerRadius = UDim.new(0, 11)
    rc.Parent = tile
    local ts = Instance.new("UIStroke")
    ts.Color = SURFACE
    ts.Transparency = 0.93
    ts.Thickness = 1
    ts.Parent = tile

    local lbl = Instance.new("TextLabel")
    lbl.BackgroundTransparency = 1
    lbl.Position = UDim2.new(0, 10, 0, 0)
    lbl.Size = UDim2.new(1, -54, 1, 0)
    lbl.FontFace = FONT
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.TextWrapped = true
    lbl.Text = labelText
    lbl.Parent = tile

    local track = Instance.new("Frame")
    track.Position = UDim2.new(1, -38, 0.5, -8)
    track.Size = UDim2.new(0, 28, 0, 16)
    track.BorderSizePixel = 0
    track.Parent = tile
    local tc = Instance.new("UICorner")
    tc.CornerRadius = UDim.new(1, 0)
    tc.Parent = track
    local knob = Instance.new("Frame")
    knob.Size = UDim2.new(0, 12, 0, 12)
    knob.BorderSizePixel = 0
    knob.Parent = track
    local kc = Instance.new("UICorner")
    kc.CornerRadius = UDim.new(1, 0)
    kc.Parent = knob

    local function refresh()
        local on = CFG[keys[1]]
        tile.BackgroundColor3 = on and ACCENT or SURFACE
        tile.BackgroundTransparency = on and 0.88 or 0.95
        ts.Color = on and ACCENT or SURFACE
        ts.Transparency = on and 0.6 or 0.93
        lbl.TextColor3 = on and Color3.fromRGB(244, 255, 250) or Color3.fromRGB(170, 180, 198)
        track.BackgroundColor3 = on and ACCENT or Color3.fromRGB(85, 94, 112)
        knob.BackgroundColor3 = on and Color3.fromRGB(12, 40, 30) or Color3.fromRGB(220, 226, 238)
        knob.Position = on and UDim2.new(1, -14, 0.5, -6) or UDim2.new(0, 2, 0.5, -6)
    end
    refresh()
    toggleRows[key] = refresh
    tile.MouseButton1Click:Connect(function()
        local v = not CFG[keys[1]]
        for _, k in ipairs(keys) do CFG[k] = v end
        refresh()
        X.save()
    end)
end

-- 4 grouped switches (Anti-AFK is always on)
makeToggle(16, 364, 344, "เข้าเวรอัตโนมัติ  (ลงชื่อ • กด \"อยู่\" • ออกจากโต๊ะ)",
    { "AutoDuty", "AutoStill", "StepAway", "Wander" })
makeToggle(16, 406, 344, "ดูแลตัวเอง  (กิน/ดื่ม • ซื้อ • ตุน 3 ชิ้น)",
    { "AutoEat", "AutoBuy", "StockUp" })
makeToggle(16, 448, 168, "ใส่ชุดช่อง 1", { "AutoOutfit" })
makeToggle(192, 448, 168, "วิ่ง (Shift) ตอนไกล", { "AutoRun" })

-- ===== action buttons + footer ==========================================
local function makeButton(x, text, color, onClick)
    local b = Instance.new("TextButton")
    b.Position = UDim2.new(0, x, 0, 500)
    b.Size = UDim2.new(0, 168, 0, 38)
    b.BackgroundColor3 = color
    b.BorderSizePixel = 0
    b.AutoButtonColor = true
    b.FontFace = FONT_BOLD
    b.TextSize = 13
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Text = text
    b.Parent = panel
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 11)
    c.Parent = b
    b.MouseButton1Click:Connect(onClick)
    return b
end

makeButton(16, "ลงชื่อทันที", Color3.fromRGB(34, 150, 112), function()
    local _, duty = getDutyUI()
    if duty and duty.Visible then return end
    local prompt = findDutyPrompt()
    if prompt then
        nextSignAt = os.clock() + 2.5
        firePrompt(prompt)
        STATS.Sign = STATS.Sign + 1
    end
end)

makeButton(192, "กด \"อยู่\" ทันที", Color3.fromRGB(196, 128, 42), function()
    local _, _, still, btn = getDutyUI()
    if still and still.Visible and btn then
        clickButton(btn)
        STATS.Still = STATS.Still + 1
        lastStillClickAt = os.clock()
        stillPendingAt = os.clock() + 1.2
    end
end)

local footer = makeText(panel, 16, 544, 344, 16, 11, false, TEXT_SUB, Enum.TextXAlignment.Center)

-- panel status refresh
local function barColor(v, hard, soft)
    if v <= hard then return Color3.fromRGB(255, 108, 98) end
    if v <= soft then return YELLOW end
    return ACCENT
end

task.spawn(function()
    while alive() do
        pcall(function()
            local _, duty, still = getDutyUI()
            local onDuty = duty and duty.Visible
            local timerTxt, penaltyTxt = getDutyLabels(duty)
            local prompt = findDutyPrompt()
            local dist = prompt and promptDistance(prompt)
            local eating = LP:GetAttribute("SurvivalEating") ~= nil

            -- card 1: what is the soldier doing right now
            local big, bigColor, sub = "", YELLOW, ""
            if onDuty then
                big, bigColor = "● อยู่เวร", GREEN
                sub = (timerTxt ~= "" and timerTxt or "กำลังเข้าเวร")
                if penaltyTxt ~= "" then sub = sub .. "  |  " .. penaltyTxt end
                if still and still.Visible then sub = "กำลังกด \"อยู่\" ..." end
            elseif eating then
                big, bigColor, sub = "● กำลังกิน/ดื่ม", BLUE, tostring(STATS.SurvivalMsg)
            elseif outfitHold then
                big, bigColor, sub = "● กำลังไปใส่ชุด", BLUE, tostring(outfitMsg)
            elseif dutyHold or STATS.DutyWalking then
                big, bigColor = "● เดินไปลงชื่อเวร", BLUE
                sub = dist and string.format("ห่างสมุดเวร %d ม.", math.floor(dist)) or tostring(dutyMsg)
            elseif walkBusy or survivalHold then
                big, bigColor, sub = "● กำลังเดินทาง", BLUE, tostring(STATS.SurvivalMsg)
            else
                big, bigColor = "● ยังไม่เข้าเวร", YELLOW
                if not prompt then
                    sub = "ยังไม่พบสมุดเวร"
                elseif dist then
                    sub = string.format("สมุดเวรห่าง %d ม. • %s", math.floor(dist), tostring(dutyMsg ~= "" and dutyMsg or "รอ"))
                else
                    sub = tostring(dutyMsg)
                end
            end
            dutyBig.Text, dutyBig.TextColor3 = big, bigColor
            dutySub.Text = sub

            -- card 2: rank forecast
            local fc = computeForecast()
            if not fc then
                rankTitle.Text, rankExp.Text, rankSub.Text = "ยศถัดไป: -", "", ""
                rankFill.Size = UDim2.new(0, 0, 1, 0)
            elseif fc.maxed then
                rankTitle.Text = "ยศ " .. fc.cur
                rankExp.Text = tostring(fc.exp) .. " EXP"
                rankSub.Text = "ไม่ต้องใช้ EXP เลื่อนยศต่อ"
                rankFill.Size = UDim2.new(1, 0, 1, 0)
            else
                rankTitle.Text = string.format("%s  →  %s", fc.cur, fc.nxt)
                rankExp.Text = string.format("%d / %d", fc.exp, fc.need)
                rankFill.Size = UDim2.new(math.clamp(fc.exp / math.max(fc.need, 1), 0, 1), 0, 1, 0)
                if fc.left <= 0 then
                    rankFill.BackgroundColor3 = GREEN
                    rankSub.Text = (fc.kind == "round") and "EXP ครบแล้ว • รอรอบฝึก/ครูฝึกให้ยศ" or "EXP ครบแล้ว • รอเลื่อนยศ"
                else
                    rankFill.BackgroundColor3 = BLUE
                    rankSub.Text = string.format("เหลือ %d EXP • อีกประมาณ %s ชม.\n(เวรให้ +%d ทุก %d นาที ถ้าอยู่เวรต่อเนื่อง)",
                        fc.left, fmtHM(fc.secs), fc.amt, math.floor(fc.interval / 60 + 0.5))
                end
            end

            -- card 3: hunger / thirst
            local h, th = getSurvivalLevels()
            local hard, soft = CFG.EatAt or 10, math.max(CFG.EatOffDuty or 10, 25)
            hungerFill.Size = UDim2.new(math.clamp(h / 100, 0, 1), 0, 1, 0)
            thirstFill.Size = UDim2.new(math.clamp(th / 100, 0, 1), 0, 1, 0)
            hungerFill.BackgroundColor3 = barColor(h, hard, soft)
            thirstFill.BackgroundColor3 = barColor(th, hard, soft)
            hungerPct.Text = string.format("%d%%", math.floor(h))
            thirstPct.Text = string.format("%d%%", math.floor(th))
            local bottle = tonumber(LP:GetAttribute("SurvivalBottle")) or 0
            local wallet = tonumber(LP:GetAttribute("WalletBal")) or 0
            bodyMoney.Text = string.format("฿%d", math.floor(wallet))
            bodyBag.Text = string.format("กระเป๋า: %s • ขวด %d", bagSummary(), bottle)
            local msg = tostring(STATS.SurvivalMsg)
            if onDuty and (h <= hard or th <= hard) and msg == "ปกติ" then
                msg = string.format("ต่ำกว่า %d%% แล้ว • จะกิน/ดื่มทันทีที่ออกเวร", hard)
            end
            bodyMsg.Text = "กิน/ดื่ม: " .. msg
            bodyMsg.TextColor3 = (h <= hard or th <= hard) and YELLOW or TEXT_SUB

            footer.Text = string.format(
                "ลงชื่อ %d • อยู่ %d • กิน %d • ซื้อ %d • ชุด %d • AFK %d",
                STATS.Sign, STATS.Still, STATS.Eat, STATS.Buy, STATS.Outfit or 0, STATS.Afk)
        end)
        task.wait(0.2)
    end
end)


end)()

-- RightShift show/hide
local keyConn = UIS.InputBegan:Connect(function(input)
    if input.KeyCode == Enum.KeyCode.RightShift then
        panel.Visible = not panel.Visible
        shadow.Visible = panel.Visible
    end
end)
CLEANUP[#CLEANUP + 1] = function() keyConn:Disconnect() end

_G.PawSoldiersDebug = {
    CFG = CFG, STATS = STATS,
    tryBuy = tryBuy, walkToSpots = walkToSpots,
    collectSpotsAround = collectSpotsAround,
}

X.save()
CLEANUP[#CLEANUP + 1] = function() X.save() end
print("[PawSoldiers] loaded — walk-duty / still / anti-AFK / walk-shop / auto-outfit ready")
