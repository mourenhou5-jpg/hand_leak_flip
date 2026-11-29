-- hand_leak_flip  v2.6.0  (kmod / Android + Windows)
--
-- v2.3.6 的关键转向：**不再硬改 actor 位置**。
--   v2.3.5 每 tick 把牌拉回 target，游戏动画每帧又把牌拉回原位 —— 两边对着干，
--   抽牌重排时整排一起较劲，肉眼就是"卡牌上下乱动"。
--   位置不是我们能抢的字段：它由 Timeline 每帧驱动。
--   => MOVE=false，位置一个字节都不写，抖动立刻消失。
--
--   改用**缩放**来缓解"顶部被裁 / 两侧出界"：
--   actor 的 ActorScale3D 不是动画字段，改一次就一直有效（
--   CardBackV2.RelativeScale3D 的 -1/-1/1 镜像就是这么长期保留的）。
--   牌整体缩到 CARD_SCALE，视觉高度和整排宽度同比缩小，
--   顶部裁掉的绝对像素和两侧出界的距离都跟着变小，而且完全不抖。
--
-- 血泪史（每一版都是实测日志逼出来的）：
--   v2.1.0  新建 {X,Y,Z} table 传参 -> kmod 的 FVector 只认部分字段，Y/Z 丢成 0，
--           牌瞬移到 (x,0,0)，看着"全飞到天上"。
--   v2.2.0  改成拿原 FVector 原地改 X —— 但只赋 X，回写时 Y/Z 被清零。
--   v2.3.2  改成只赋 Y —— 回写把 X/Z 清零，牌落到 (0,70,0)。
--           => 铁律：X/Y/Z 三个字段必须全部显式赋值，缺一个就被清零。
--   v2.3.3  修了三轴，但基准取样取在**飞入动画途中**（y≈-4 而不是 -199），
--           want 值本身就是错的，牌又被扔到 (0,65,0)。
--
-- v2.3.5 的核心：**位置稳定后才 arm**。
--   手牌 actor 生成后有一段飞入/重排动画，期间坐标一直在变。
--   连续 5 个 tick（约 250 ms）位置不动才算稳定，这时才记基准、才开始写。
--   arm 之前一个字都不写，避免和动画抢位置。
--   已 arm 的牌若偏离基准 > 30 个单位，视为游戏重排，重新取基准再 arm。
--
-- 位置策略：LAYOUT=false —— 横向完全不动（= 用户满意的第一版观感），
--   只加一个纵向补偿 DROP_Y，把被屏幕顶边裁掉的半张牌推下来。

local MOD = "[FlipOpp]"

local TICK_MS   = 10      -- requested, real cadence ~50 ms (20 Hz)
local START_MS  = 3000
local ARM_TICKS = 5       -- 连续多少个 tick 位置不变才算稳定

-- 翻面
local REVEAL    = true

-- 位置
local MOVE      = false   -- 关闭：每 tick 硬改 actor 位置会和 Timeline 打架（抖）
local FT_MOVE   = false   -- 实测无效：originalTransform 是记录字段，Timeline 不读，改了牌不动
local COMP_MOVE = false   -- 组件 RelativeLocation 偏移（实测视觉无效，关掉）
local FOV_ON, FOV_TARGET = true, 110.0   -- 相机视野基础值（对手牌少时用这个）
local FOV_AUTO, FOV_MAX  = true, 124.0   -- 自适应：牌越多视野越宽，上限 FOV_MAX
local fovWant            = 110.0         -- layoutPass 每帧算出来的目标视野
local LAYOUT    = false   -- false = 保持游戏原生横向排布（= 第一版的观感）
local PER_ROW   = 5       -- 仅 LAYOUT=true 时生效
local XGAP      = 40.0
local ROW_DZ    = 44.0
local FAN_W     = 78.0
local DROP_Y    = 70.0    -- 仅在 MOVE=true 时生效；y 增大 = 往屏幕下方移
local DROP_Z    = 0.0

-- 缩放（不动位置，只缩小牌；不抖）
local SCALE_ON   = false
local CARD_SCALE = 0.75   -- 1.0 = 原生大小；越小越不容易被顶边裁 / 两侧出界

local PROBE     = true

local stats = { ticks = 0, writes = 0, same = 0, noMat = 0, fail = 0,
                opp = 0, moved = 0, movedTry = 0, rows = 0, armed = 0, probe = 0,
                scaled = 0, ft = 0, cm = 0, cmb = 0 }
local lastHalf = 0.0
local coverDone = {}
local baseX, baseY, baseZ = {}, {}, {}
local wroteX, wroteY = {}, {}
local seen = {}                    -- key -> { x, y, z, n, armed }
local propsDumped = false

local function safe(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    if not ok then return false end
    return v == true
end

local function addr(o)
    if o == nil then return nil end
    local a = nil
    pcall(function() a = o:GetAddress() end)
    if a == nil then return nil end
    return tostring(a)
end

local function fnameOf(o)
    if o == nil then return nil end
    local out = nil
    pcall(function() out = o:GetFullName() end)
    if out == nil then return nil end
    return tostring(out)
end

local function matAt(smc, i)
    if not safe(smc) then return nil end
    local m = nil
    pcall(function() m = smc:GetMaterial(i) end)
    if m == nil or not safe(m) then return nil end
    return m
end

local function shortMat(o)
    local nm = fnameOf(o)
    if nm == nil then return "obj@" .. tostring(addr(o)) end
    local i = string.find(nm, "MID_", 1, true)
    if i == nil then i = string.find(nm, "/Game/", 1, true) end
    if i == nil then return nm end
    return string.sub(nm, i)
end

local function parts(c)
    local look, a, b, m = nil, nil, nil, nil
    pcall(function() look = c.HandCardLook end)
    if safe(look) then
        pcall(function() a = look.CardV2 end)
        pcall(function() b = look.CardBackV2 end)
        pcall(function() m = look.StaticMesh end)
    end
    return look, a, b, m
end

local function hideCover(card)
    local key = addr(card)
    if key ~= nil and coverDone[key] then return end
    local ok, cov = pcall(function() return card.coverPlane end)
    if not ok or not safe(cov) then return end
    pcall(function() cov.bHiddenInGame = true end)
    pcall(function() cov.bVisible = false end)
    pcall(function() cov.RelativeScale3D = { X = 0.0001, Y = 0.0001, Z = 0.0001 } end)
    if key ~= nil then coverDone[key] = true end
end

local function pickFace(a, b, m)
    local fm = matAt(a, 0); if fm ~= nil then return fm, "CardV2" end
    local bm = matAt(b, 0); if bm ~= nil then return bm, "CardBackV2" end
    local mm = matAt(m, 0); if mm ~= nil then return mm, "StaticMesh" end
    return nil, "none"
end

local function locOf(c)
    local p = nil
    pcall(function() p = c:K2_GetActorLocation() end)
    local x, y, z = 0.0, 0.0, 0.0
    if p ~= nil then
        pcall(function() x = p.X end)
        pcall(function() y = p.Y end)
        pcall(function() z = p.Z end)
    end
    return x, y, z
end

-- X/Y/Z 三个字段必须全部显式赋值：只赋一个的话，另外两个回写时会被清零
-- 缩放：ActorScale3D 不是动画字段，写一次长期有效（和 CardBackV2 的 -1/-1/1 镜像同理）。
-- 三轴必须全部显式赋值 —— 只赋一轴，另外两轴会被清零（v2.3.2 的教训）。
local baseScale = {}
local function scaleCard(c, k)
    if not SCALE_ON then return false end
    local ok, cur = pcall(function() return c.ActorScale3D end)
    if not ok or cur == nil then return false end
    local sx, sy, sz = 1.0, 1.0, 1.0
    pcall(function() sx = cur.X end)
    pcall(function() sy = cur.Y end)
    pcall(function() sz = cur.Z end)

    local bs = baseScale[k]
    if bs == nil then
        bs = { sx = sx, sy = sy, sz = sz }
        baseScale[k] = bs
    end

    local wx = bs.sx * CARD_SCALE
    local wy = bs.sy * CARD_SCALE
    local wz = bs.sz * CARD_SCALE
    if math.abs(sx - wx) < 0.005 and math.abs(sy - wy) < 0.005
       and math.abs(sz - wz) < 0.005 then
        return true
    end

    pcall(function() cur.X = wx end)
    pcall(function() cur.Y = wy end)
    pcall(function() cur.Z = wz end)
    local ok2 = pcall(function() c.ActorScale3D = cur end)
    if not ok2 then
        ok2 = pcall(function() return c:SetActorScale3D(cur) end)
    end
    return ok2
end

-- ===== 正解实验：改 originalTransform（Timeline 的输入基准） =====
-- 实测 T=-96.99/-205.10/66.00 与 actor 位置完全一致，说明它就是"牌的基准位置"。
-- 游戏的 Timeline 用 基准 + 动画偏移 算每帧坐标；我们改基准，
-- 游戏自己就会把牌算到偏移后的位置，永远不需要每帧纠偏 => 不抖。
local ftBase = {}
local function shiftOriginal(c, k)
    local ok, v = pcall(function() return c.originalTransform end)
    if not ok or v == nil then return false, "noft" end
    local t = nil
    pcall(function() t = v.Translation end)
    if t == nil then return false, "noT" end
    local ty = nil
    pcall(function() ty = t.Y end)
    if ty == nil then return false, "noY" end

    local b = ftBase[k]
    if b == nil then
        ftBase[k] = ty
        b = ty
    elseif math.abs(ty - b) > 30.0 and math.abs(ty - (b + DROP_Y)) > 30.0 then
        -- 游戏重设了基准（新牌 / 重排），跟着更新
        ftBase[k] = ty
        b = ty
    end

    local target = b + DROP_Y
    if math.abs(ty - target) < 0.5 then return true, "already" end

    local s1 = pcall(function() t.Y = target end)
    local s2 = pcall(function() v.Translation = t end)
    local s3 = pcall(function() c.originalTransform = v end)
    return (s2 or s3), string.format("base=%.1f target=%.1f write=%s/%s/%s",
        b, target, tostring(s1), tostring(s2), tostring(s3))
end

-- ===== 方案三：改牌面组件自身的 RelativeLocation =====
-- originalTransform 实测写进去了（write=true/true/true）但渲染位置没动：
--   它是"记录字段"，Timeline 不读它，P[] 里 now 仍等于原生 y。
-- 所以只能改真正参与渲染的组件。CardV2 / CardBackV2 的 RelativeScale3D
-- 从第一版设到现在一直没被覆盖（-1/-1/1 镜像还在），说明**组件自身属性
-- 不在 Timeline 的驱动范围内** —— 改它们的 RelativeLocation 应该同样稳定。
local compBase = {}
local function shiftComp(comp, dy, tag)
    if not safe(comp) then return false, "unsafe" end
    local k = addr(comp)
    if k == nil then return false, "noaddr" end
    local ok, loc = pcall(function() return comp.RelativeLocation end)
    if not ok or loc == nil then return false, "noloc" end
    local x, y, z = 0.0, 0.0, 0.0
    pcall(function() x = loc.X end)
    pcall(function() y = loc.Y end)
    pcall(function() z = loc.Z end)

    local b = compBase[k]
    if b == nil then compBase[k] = y; b = y end
    local target = b + dy
    if math.abs(y - target) < 0.05 then return true, "already" end
    if math.abs(y - b) > 30.0 and math.abs(y - target) > 30.0 then
        compBase[k] = y; b = y; target = b + dy
    end

    pcall(function() loc.X = x end)
    pcall(function() loc.Y = target end)
    pcall(function() loc.Z = z end)
    local s = pcall(function() comp.RelativeLocation = loc end)
    return s, string.format("%s base=%.2f y=%.2f target=%.2f set=%s",
        tag, b, y, target, tostring(s))
end

local function moveXZ(c, targetX, targetY, targetZ)
    local cur = nil
    pcall(function() cur = c:K2_GetActorLocation() end)
    if cur == nil then return false, "noLoc" end
    local cx, cy, cz = 0.0, 0.0, 0.0
    pcall(function() cx = cur.X end)
    pcall(function() cy = cur.Y end)
    pcall(function() cz = cur.Z end)

    local nx = targetX; if nx == nil then nx = cx end
    local ny = targetY; if ny == nil then ny = cy end
    local nz = targetZ; if nz == nil then nz = cz end

    local p = nil
    pcall(function() p = c:K2_GetActorLocation() end)
    if p == nil then return false, "noLoc2" end
    local setOk = pcall(function() p.X = nx end)
    pcall(function() p.Y = ny end)
    pcall(function() p.Z = nz end)

    local ok = pcall(function() return c:K2_SetActorLocation(p, false, nil, true) end)
    if not ok then
        ok = pcall(function() return c:K2_SetActorLocation(p, true, nil, false) end)
    end
    if not ok then
        ok = pcall(function() return c:SetActorLocation(p) end)
    end
    if not ok then return false, "setFailed" end

    local q = nil
    pcall(function() q = c:K2_GetActorLocation() end)
    local rx, ry, rz = 0.0, 0.0, 0.0
    if q ~= nil then
        pcall(function() rx = q.X end)
        pcall(function() ry = q.Y end)
        pcall(function() rz = q.Z end)
    end
    return true, string.format("want %.1f/%.1f/%.1f -> got %.1f/%.1f/%.1f xset=%s",
        nx, ny, nz, rx, ry, rz, tostring(setOk))
end

local function collect(cards)
    local list = {}
    for _, c in ipairs(cards) do
        if safe(c) then
            local loc = nil
            pcall(function() loc = c.CardLocation end)
            if loc == 4 then
                local x, y, z = locOf(c)
                -- actor 刚 spawn 时位置还是 (0,0,0)，不能当基准
                if math.abs(x) > 0.05 or math.abs(y) > 0.05 or math.abs(z) > 0.05 then
                    list[#list + 1] = { card = c, x = x, y = y, z = z, key = addr(c) }
                end
            end
        end
    end
    table.sort(list, function(p, q) return p.x < q.x end)
    return list
end

-- 位置稳定 ARM_TICKS 个 tick 后记基准；arm 之前不写任何坐标
local function armPass(list)
    local armedCount = 0
    for i = 1, #list do
        local e = list[i]
        local k = e.key
        e.armed = false
        if k ~= nil then
            local s = seen[k]
            if s == nil then
                s = { x = e.x, y = e.y, z = e.z, n = 0, armed = false }
                seen[k] = s
            elseif not s.armed then
                if math.abs(e.x - s.x) < 1.0 and math.abs(e.y - s.y) < 1.0
                   and math.abs(e.z - s.z) < 1.0 then
                    s.n = s.n + 1
                else
                    s.x, s.y, s.z = e.x, e.y, e.z
                    s.n = 0
                end
            end

            if not s.armed and s.n >= ARM_TICKS then
                s.armed = true
                baseX[k], baseY[k], baseZ[k] = e.x, e.y, e.z
                wroteX[k], wroteY[k] = nil, nil
            end

            if s.armed and math.abs(e.x - (baseX[k] or e.x)) > 30.0 then
                -- 游戏重排（新抽牌把整排推开）：重新取基准，重新计数
                baseX[k], baseY[k], baseZ[k] = e.x, e.y, e.z
                wroteX[k], wroteY[k] = nil, nil
            end

            e.armed = s.armed
            e.bx = baseX[k] or e.x
            e.by = baseY[k] or e.y
            e.bz = baseZ[k] or e.z
            if e.armed then armedCount = armedCount + 1 end
        else
            e.bx, e.by, e.bz = e.x, e.y, e.z
        end
    end
    stats.armed = armedCount
    table.sort(list, function(p, q) return p.bx < q.bx end)
end

local function layoutPass(list)
    local n = #list
    local rows = math.ceil(n / PER_ROW)
    stats.rows = rows

    local sum, cnt = 0.0, 0
    for i = 1, n do
        if list[i].armed then sum = sum + list[i].bx; cnt = cnt + 1 end
    end
    local mid = 0.0
    if cnt > 0 then mid = sum / cnt end

    local halfBase = 0.0
    for i = 1, n do
        if list[i].armed then
            local d = math.abs(list[i].bx - mid)
            if d > halfBase then halfBase = d end
        end
    end
    lastHalf = halfBase
    if FOV_AUTO then
        local want = 90.0 + (halfBase - 70.0) * 0.55
        if want < FOV_TARGET then want = FOV_TARGET end
        if want > FOV_MAX then want = FOV_MAX end
        fovWant = want
    else
        fovWant = FOV_TARGET
    end

    for i = 1, n do
        local e = list[i]
        local row = 0
        local tx = nil                       -- nil = 横向保持原生
        if LAYOUT then
            row = math.floor((i - 1) / PER_ROW)
            local col = (i - 1) % PER_ROW
            local c2 = math.min(PER_ROW, n - row * PER_ROW)
            local gap = XGAP
            if c2 > 1 then
                local maxHalf = (c2 - 1) / 2.0 * gap
                if maxHalf > FAN_W then gap = FAN_W * 2.0 / (c2 - 1) end
            end
            if gap < 26.0 then gap = 26.0 end
            tx = mid + (col - (c2 - 1) / 2.0) * gap
        end
        e.tx = tx
        e.ty = (e.by or e.y) + DROP_Y - row * ROW_DZ
        e.tz = (e.bz or e.z) + DROP_Z
    end
    return mid, halfBase
end

local function syncPass()
    local ok, cards = pcall(FindAllOf, "BP_HandCard_C")
    if not ok or cards == nil then return 0 end

    local list = collect(cards)
    local n = #list
    if n == 0 then return 0 end

    armPass(list)
    layoutPass(list)

    for i = 1, n do
        local e = list[i]
        local c = e.card

        hideCover(c)

        local look, a, b, m = parts(c)
        if safe(look) and REVEAL then
            local fm = pickFace(a, b, m)
            if fm == nil then
                stats.noMat = stats.noMat + 1
            elseif safe(b) then
                pcall(function() b.bHiddenInGame = false end)
                pcall(function() b.bVisible = true end)
                local cur = matAt(b, 0)
                local ca, fa = addr(cur), addr(fm)
                if ca ~= nil and fa ~= nil and ca == fa then
                    stats.same = stats.same + 1
                else
                    if pcall(function() b:SetMaterial(0, fm) end) then
                        stats.writes = stats.writes + 1
                    else
                        stats.fail = stats.fail + 1
                    end
                end
                pcall(function()
                    b.RelativeScale3D = { X = -1.0, Y = -1.0, Z = 1.0 }
                end)
            end
        end

        -- 缩放（不碰位置，所以不会和动画打架）
        if SCALE_ON then
            local k = e.key or addr(c)
            if scaleCard(c, k) then stats.scaled = stats.scaled + 1 end
        end

        -- 方案三：组件相对位置偏移（不经过 actor，所以不和 Timeline 抢）
        if COMP_MOVE and e.armed then
            local kk = e.key or addr(c)
            local _, aa, bb = parts(c)
            if aa ~= nil and stats.cm < 8 then
                local oks, infos = shiftComp(aa, DROP_Y, "V2")
                stats.cm = (stats.cm or 0) + 1
                print(MOD .. " CM[" .. i .. "] " .. tostring(oks) .. " " .. tostring(infos))
            end
            if bb ~= nil and stats.cmb < 8 then
                local oks2, infos2 = shiftComp(bb, DROP_Y, "Back")
                stats.cmb = (stats.cmb or 0) + 1
                print(MOD .. " CM[" .. i .. "] " .. tostring(oks2) .. " " .. tostring(infos2))
            end
        end

        if FT_MOVE and e.armed then
            local okf, infof = shiftOriginal(c, e.key or addr(c))
            stats.ft = (stats.ft or 0) + 1
            if stats.ft <= 6 then
                print(MOD .. " FT[" .. i .. "] ok=" .. tostring(okf) .. " " .. tostring(infof))
            end
        end

        -- 位置补偿（MOVE=true 时每 tick 纠偏，会抖）
        -- 关 MOVE 用 FT_MOVE 的 originalTransform 方案就不会抖
        if MOVE and e.armed and e.ty ~= nil then
            -- 位置由游戏动画驱动，写一次会被下一帧拉回。
            -- 所以每 tick 都拿**实际位置**和**目标位置**比，差得多就重写。
            local dy = math.abs(e.y - e.ty)
            local dx = 0.0
            if e.tx ~= nil then dx = math.abs(e.x - e.tx) end
            local need = (dy > 2.0) or (dx > 2.0)
            if need then
                stats.movedTry = stats.movedTry + 1
                local ok2, info = moveXZ(c, e.tx, e.ty, e.tz)
                if ok2 then
                    stats.moved = stats.moved + 1
                    wroteX[e.key] = e.tx
                    wroteY[e.key] = e.ty
                end
                if stats.probe < 3 then
                    stats.probe = (stats.probe or 0) + 1
                    print(MOD .. " MOVE[" .. i .. "] " .. tostring(info))
                end
            end
        end
    end
    return n
end

local tfDumped = false
local function dumpOneTransform(c, propName, getter)
    local ok, v = pcall(getter)
    if not ok or v == nil then
        print(MOD .. " TF " .. propName .. " = nil")
        return
    end
    local out = {}
    pcall(function()
        v:ForEachProperty(function(p)
            out[#out + 1] = tostring(p.name) .. ":" .. tostring(p.type)
        end)
    end)
    local tx, ty, tz = "?", "?", "?"
    pcall(function()
        local t = v.Translation
        if t ~= nil then
            pcall(function() tx = string.format("%.2f", t.X) end)
            pcall(function() ty = string.format("%.2f", t.Y) end)
            pcall(function() tz = string.format("%.2f", t.Z) end)
        end
    end)
    print(MOD .. " TF " .. propName .. " props=[" .. table.concat(out, ",") .. "] T="
        .. tostring(tx) .. "/" .. tostring(ty) .. "/" .. tostring(tz))
end

-- 探测"位置源数据"：如果游戏的 Timeline 是从这些字段推位置，
-- 改它们 => 牌整体平移且**不会被每帧拉回**（这是唯一不抖的移动方式）。
local function dumpTransforms(c)
    if tfDumped then return end
    tfDumped = true
    dumpOneTransform(c, "originalTransform", function() return c.originalTransform end)
    dumpOneTransform(c, "flyToTransform", function() return c.flyToTransform end)
    dumpOneTransform(c, "tmpFlyToLocation", function() return c.tmpFlyToLocation end)
    dumpOneTransform(c, "GotchaGoal", function() return c.GotchaGoal end)
    dumpOneTransform(c, "TopCardHelpLocation", function() return c.TopCardHelpLocation end)
    -- 顺便看看 actor scale 到底能不能读（v2.3.6 的 scaled=0 说明读不到）
    local sok, sv = pcall(function() return c.ActorScale3D end)
    if sok and sv ~= nil then
        local sx, sy, sz = "?", "?", "?"
        pcall(function() sx = tostring(sv.X) end)
        pcall(function() sy = tostring(sv.Y) end)
        pcall(function() sz = tostring(sv.Z) end)
        print(MOD .. " TF ActorScale3D=" .. sx .. "/" .. sy .. "/" .. sz)
    else
        print(MOD .. " TF ActorScale3D unreadable")
    end
end

local function dumpProps(c)
    if propsDumped then return end
    propsDumped = true
    local ok, props = pcall(function() return c:GetProperties() end)
    if not ok or props == nil then print(MOD .. " PROPS: none") return end
    local out = {}
    for _, p in ipairs(props) do
        local key = tostring(p.name)
        -- 只留跟牌名/牌面有关的，避免刷屏
        if string.find(key, "[Nn]ame") or string.find(key, "Card")
           or string.find(key, "[Tt]itle") or string.find(key, "[Tt]ext") then
            out[#out + 1] = key .. ":" .. tostring(p.type)
        end
    end
    print(MOD .. " PROPS " .. table.concat(out, " "))
end

local function probeAll()
    local ok, cards = pcall(FindAllOf, "BP_HandCard_C")
    if not ok or cards == nil then print(MOD .. " PROBE: none") return end
    local list = collect(cards)
    if #list == 0 then print(MOD .. " PROBE: none") return end
    dumpProps(list[1].card)
    dumpTransforms(list[1].card)
    for i = 1, math.min(#list, 10) do
        local e = list[i]
        local c = e.card
        local look, a, b = parts(c)
        print(MOD .. " P[" .. i .. "] id=" .. tostring(c.CardID)
            .. " now=" .. string.format("%.1f/%.1f/%.1f", e.x, e.y, e.z)
            .. " base=" .. string.format("%.1f/%.1f/%.1f", e.bx or e.x, e.by or e.y, e.bz or e.z)
            .. " arm=" .. tostring(e.armed)
            .. " | V2=" .. shortMat(matAt(a, 0))
            .. " | Back=" .. shortMat(matAt(b, 0)))
    end
end

local function report()
    print(MOD .. " STATS ticks=" .. stats.ticks
        .. " opp=" .. stats.opp
        .. " armed=" .. stats.armed
        .. " rows=" .. stats.rows
        .. " writes=" .. stats.writes
        .. " same=" .. stats.same
        .. " noMat=" .. stats.noMat
        .. " scaled=" .. stats.scaled
        .. " moved=" .. stats.moved .. "/" .. stats.movedTry
        .. " fail=" .. stats.fail
        .. " half=" .. string.format("%.1f", lastHalf)
        .. " move=" .. tostring(MOVE) .. " scale=" .. string.format("%.2f", CARD_SCALE)
        .. " dropY=" .. string.format("%.1f", DROP_Y))
    if PROBE then probeAll() end
end

function FlipOppTick()
    local ok, ret = pcall(syncPass)
    if ok then stats.opp = ret else stats.fail = stats.fail + 1 end
    stats.ticks = stats.ticks + 1
    if stats.ticks % 200 == 0 then pcall(report) end
    ExecuteWithDelay(TICK_MS, FlipOppTick)
end

local hok, herr = pcall(RegisterHook, "/Script/Engine.PlayerController:ClientRestart", function()
    stats.ticks, stats.writes, stats.same, stats.noMat = 0, 0, 0, 0
    stats.fail, stats.opp, stats.moved = 0, 0, 0
    stats.movedTry, stats.rows, stats.armed, stats.probe = 0, 0, 0, 0
    stats.scaled = 0
    coverDone = {}
    baseX, baseY, baseZ = {}, {}, {}
    wroteX, wroteY = {}, {}
    baseScale = {}
    seen = {}
    lastHalf = 0.0
    print(MOD .. " ClientRestart -> new match, state reset")
end)
if not hok then print(MOD .. " hook skipped: " .. tostring(herr)) end

ExecuteWithDelay(START_MS, function()
    print(MOD .. " loaded v2.6.1 (kmod) | fovAuto " .. tostring(FOV_AUTO) .. " base " .. tostring(FOV_TARGET) .. " max " .. tostring(FOV_MAX) .. " compMove " .. tostring(COMP_MOVE) .. " ftMove " .. tostring(FT_MOVE) .. " move " .. tostring(MOVE)
        .. " scaleOn " .. tostring(SCALE_ON) .. " scale " .. CARD_SCALE
        .. " clientRestartHook=true | layout " .. tostring(LAYOUT)
        .. " dropY " .. DROP_Y .. " dropZ " .. DROP_Z
        .. " armTicks " .. ARM_TICKS
        .. " perRow " .. PER_ROW .. " xgap " .. XGAP .. " fanW " .. FAN_W)
    FlipOppTick()
end)

-- ===== v2.5.0 探针：每帧 hook（解抖的关键）+ FOV 备用路 =====
local rtN, rtLog, rtErr = 0, 0, 0
local function rtProbe(self, dt)
    local ok, e = pcall(function()
        rtN = rtN + 1
        if rtLog < 3 then
            rtLog = rtLog + 1
            print(MOD .. " RT[" .. rtLog .. "] dt=" .. tostring(dt))
        end
    end)
    if not ok and rtErr < 2 then
        rtErr = rtErr + 1
        print(MOD .. " RT err " .. tostring(e))
    end
end
ExecuteWithDelay(START_MS + 1500, function()
    local ok, id = pcall(RegisterHook, "/Script/Engine.Actor:ReceiveTick", rtProbe, nil)
    print(MOD .. " hook ReceiveTick ok=" .. tostring(ok) .. " ret=" .. tostring(id))
end)

-- FOV 真改：DefaultFOV 可写且保持（实测 90 -> 100 不反弹）
local fovCam, fovN = nil, 0
local function fovTick()
    if not FOV_ON then return end
    fovN = fovN + 1
    if fovCam == nil then
        local pcs = FindAllOf("PlayerController")
        if pcs == nil or #pcs == 0 then return end
        local okc, cam = pcall(function() return pcs[1].PlayerCameraManager end)
        if okc and cam ~= nil then
            fovCam = cam
            local ok1, f0 = pcall(function() return cam.DefaultFOV end)
            print(MOD .. " FOV grab cam ok, DefaultFOV=" .. tostring(f0))
        end
        ExecuteWithDelay(2000, fovTick)
        return
    end
    local ok, cur = pcall(function() return fovCam.DefaultFOV end)
    if ok and cur ~= nil and math.abs(cur - fovWant) > 1.5 then
        local ok2 = pcall(function() fovCam.DefaultFOV = fovWant end)
        print(MOD .. " FOV set " .. string.format("%.1f", cur) .. " -> " .. string.format("%.1f", fovWant) .. " ok=" .. tostring(ok2))
    elseif fovN <= 3 then
        print(MOD .. " FOV hold " .. tostring(cur))
    end
    ExecuteWithDelay(4000, fovTick)
end
ExecuteWithDelay(START_MS + 2500, fovTick)