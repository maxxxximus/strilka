-- cursor-fx: menu bar control for the cursor-skin helper (own cursor, motion effects, ring, click ripples).
--
-- Config lives in ~/.hammerspoon/cursor/skin.json; the helper re-reads it on SIGHUP.
-- The helper runs detached, so a Hammerspoon reload does not touch the cursor.
-- Escape hatch: ⌃⌥⌘K turns the own cursor off, or `pkill cursor-skin` from any shell.

local M = {}
local HOME = os.getenv("HOME")
local BIN = HOME .. "/.hammerspoon/bin/cursor-skin"
local CONF = HOME .. "/.hammerspoon/cursor/skin.json"
local HYPER = { "ctrl", "alt", "cmd" }

-- Motion effects and their settings; a preset that turns the own cursor on starts from these.
local FX_OFF = {
  glow = false, rainbow = false, press = false, ring = false,
  turn = "off", jelly = false, bounce = false, blur = false, follower = false,
  trail = "off", trailSec = 0.35, trailWidth = 1, trailColor = "fill",
  motionFx = "off", partSec = 0, partAmount = 1, partSize = 1, partColor = "auto",
}

local DEFAULTS = {
  skin = false, shape = "system", outlineWidth = 2, fill = "#000000", outline = "#FFFFFF",
  scale = 1, shadow = true,
  ring = false, ringColor = "#FFD60AE6", ringRadius = 22, ringWidth = 3,
  ripples = true, leftColor = "#FFD60AF2", rightColor = "#4DB3FFF2",
  screenFlash = true, showInCaptures = false, clickFx = "ripple",
  clickSize = 1, clickDouble = true, holdRing = false, clickSound = "off",
  image = "", imageWidth = 24, imageHotspot = { 0, 0 },
  exclude = { "com.codeweavers.CrossOver", "wine", "cs2", "steam" },
  captureWhenRunning = { "com.obsproject.obs-studio" },
}
for k, v in pairs(FX_OFF) do DEFAULTS[k] = v end

local SHAPES = {
  { "system", "Системна" }, { "modern", "Сучасна, без хвостика" }, { "sail", "Обтічна" }, { "sharp", "Гостра" },
  { "round", "Округла" }, { "wide", "Широка" }, { "navigator", "Навігатор" }, { "pixel", "Піксельна, як у 90-х" },
}
local KNOWN_SHAPE = { image = true }
for _, s in ipairs(SHAPES) do KNOWN_SHAPE[s[1]] = true end

local COLORS = {
  { "Білий", "#FFFFFF" }, { "Чорний", "#000000" }, { "Жовтий", "#FFD60A" },
  { "Зелений неон", "#3DF58A" }, { "Рожевий", "#FF2D7A" }, { "Блакитний", "#3DB8FF" },
  { "Помаранчевий", "#FF8A00" }, { "Фіолетовий", "#9B5CFF" },
}

-- macOS grows the cursor on a shake unless this is set; the helper follows it by default.
local SHAKE_DEFAULT = not (hs.execute("/usr/bin/defaults read -g CGDisableCursorLocationMagnification 2>/dev/null") or ""):match("1")

local PRESETS = {
  { "Системний (вимкнути свій)", { skin = false } },
  { "Класика, обводка +2", { skin = true, shape = "system", outlineWidth = 2, fill = "#000000", outline = "#FFFFFF", scale = 1 } },
  { "Контраст: біла заливка, чорна +3", { skin = true, shape = "system", outlineWidth = 3, fill = "#FFFFFF", outline = "#000000", scale = 1 } },
  { "Жовтий з чорною +3", { skin = true, shape = "system", outlineWidth = 3, fill = "#FFD60A", outline = "#000000", scale = 1 } },
  { "Великий 1.5×, обводка +2", { skin = true, shape = "system", outlineWidth = 2, fill = "#000000", outline = "#FFFFFF", scale = 1.5 } },
  { "Сучасна стрілка", { skin = true, shape = "modern", outlineWidth = 1, fill = "#111111", outline = "#FFFFFF", scale = 1.25 } },
  { "Стрім: 1.25×, +3, кільце", { skin = true, shape = "system", outlineWidth = 3, fill = "#000000", outline = "#FFFFFF", scale = 1.25, ring = true, ripples = true } },
  { "Неон: чорна обтічна, зелене сяйво", { skin = true, shape = "sail", outlineWidth = 1, fill = "#111111", outline = "#3DF58A", scale = 1.25, glow = true, glowColor = "#3DF58AE6" } },
  { "Райдужна з кометою", { skin = true, shape = "modern", outlineWidth = 1.5, fill = "#FF2D7A", outline = "#FFFFFF", scale = 1.25, rainbow = true, trail = "comet" } },
  { "Жива стрілка: нахил, желе, стрічка", { skin = true, shape = "modern", outlineWidth = 1.5, fill = "#FF2D7A", outline = "#FFFFFF", scale = 1.25, turn = "tilt", jelly = true, trail = "ribbon" } },
  { "Навігатор-компас, неоновий слід", { skin = true, shape = "navigator", outlineWidth = 1.5, fill = "#3DB8FF", outline = "#FFFFFF", scale = 1.25, turn = "compass", trail = "neon", trailSec = 0.6, trailColor = "#3DB8FF" } },
  { "Довгий райдужний слід, 2 с", { skin = true, shape = "modern", outlineWidth = 1.5, fill = "#FFFFFF", outline = "#000000", scale = 1.25, trail = "ribbon", trailSec = 2, trailColor = "rainbow" } },
  { "Зоряний пил: зірочки живуть 3 с", { skin = true, shape = "sail", outlineWidth = 1.5, fill = "#FFD60A", outline = "#000000", scale = 1.25, motionFx = "sparkles", partSec = 3, partAmount = 1.8 } },
  { "Чарівна паличка: зірочки й сяйво", { skin = true, shape = "sail", outlineWidth = 1, fill = "#9B5CFF", outline = "#FFFFFF", scale = 1.25, glow = true, glowColor = "#9B5CFFE6", motionFx = "sparkles", partSec = 1.2 } },
  { "Ретро: піксельна з пікселями", { skin = true, shape = "pixel", outlineWidth = 1, fill = "#FFFFFF", outline = "#000000", scale = 1.25, motionFx = "pixels", trail = "ghost", trailSec = 0.4 } },
  { "Вогняна стрілка", { skin = true, shape = "sharp", outlineWidth = 1.5, fill = "#FF8A00", outline = "#000000", scale = 1.25, motionFx = "fire", jelly = true } },
  { "Мінімал: тонке коло на кліку", { skin = true, shape = "modern", outlineWidth = 1, fill = "#111111", outline = "#FFFFFF", scale = 1.25, ripples = true, clickFx = "thin", leftColor = "#FFFFFFE6", rightColor = "#FFFFFFE6" } },
  { "Мінімал: крапка і кільце утримання", { skin = true, shape = "system", outlineWidth = 1, fill = "#000000", outline = "#FFFFFF", scale = 1.25, ripples = true, clickFx = "dot", holdRing = true } },
  { "Зимова: сніжинки", { skin = true, shape = "round", outlineWidth = 1.5, fill = "#FFFFFF", outline = "#3DB8FF", scale = 1.25, motionFx = "snow", partSec = 2.5, bounce = true } },
}

local state = {}

local function load()
  local s = {}
  local f = io.open(CONF, "r")
  if f then
    local ok, j = pcall(hs.json.decode, f:read("*a"))
    f:close()
    if ok and type(j) == "table" then s = j end
  end
  -- older configs: "tilt" was a switch, "spin" and the non-arrow shapes are gone
  if s.turn == nil and s.tilt then s.turn = "tilt" end
  s.tilt, s.spin = nil, nil
  if s.shape and not KNOWN_SHAPE[s.shape] then s.shape = "system" end
  local OLD_CLICK = { rings = "echo", firework = "thin", confetti = "thin", stars = "ticks", splat = "dot", pop = "thin", pixels = "dot" }
  if s.clickFx and OLD_CLICK[s.clickFx] then s.clickFx = OLD_CLICK[s.clickFx] end
  for k, v in pairs(DEFAULTS) do if s[k] == nil then s[k] = v end end
  if s.shakeFind == nil then s.shakeFind = SHAKE_DEFAULT end
  state = s
end

local function running()
  local out = hs.execute("/usr/bin/pgrep -x cursor-skin")
  return out ~= nil and out:match("%d") ~= nil
end

local function needed()
  return state.skin or state.ring or state.ripples or state.screenFlash
end

local function sync()
  if needed() then
    if running() then
      hs.execute("/usr/bin/pkill -HUP -x cursor-skin")
    else
      hs.execute("/usr/bin/nohup '" .. BIN .. "' >/dev/null 2>&1 &")
    end
  elseif running() then
    hs.execute("/usr/bin/pkill -TERM -x cursor-skin")
  end
end

local function save()
  hs.fs.mkdir(HOME .. "/.hammerspoon/cursor")
  local f = io.open(CONF, "w")
  if not f then hs.alert.show("cursor-fx: не можу записати конфіг"); return end
  f:write(hs.json.encode(state, true))
  f:close()
  sync()
end

local function set(patch)
  for k, v in pairs(patch) do state[k] = v end
  save()
end

local function toggle(key) return function() set({ [key] = not state[key] }) end end

-- Effects of the own cursor: switching one on also turns the own cursor on.
local function toggleFx(key)
  return function() local on = not state[key]; set({ [key] = on, skin = on or state.skin }) end
end

local function radio(key, options, enablesSkin, extra)
  local items = {}
  for _, o in ipairs(options) do
    items[#items + 1] = { title = o[2], checked = state[key] == o[1],
      fn = function()
        local patch = { [key] = o[1], skin = (enablesSkin and o[1] ~= "off") or state.skin }
        for k, x in pairs(extra or {}) do patch[k] = x end
        set(patch)
      end }
  end
  return items
end

-- Numbers (seconds, sizes): fixed choices plus an own value.
local function numMenu(key, options, prompt, lo, hi)
  local items = {}
  local cur = tonumber(state[key]) or 0
  local matched = false
  for _, o in ipairs(options) do
    local hit = math.abs(cur - o[1]) < 1e-6
    matched = matched or hit
    items[#items + 1] = { title = o[2], checked = hit, fn = function() set({ [key] = o[1] }) end }
  end
  if prompt then
    items[#items + 1] = { title = "-" }
    items[#items + 1] = { title = matched and "Своє значення…" or ("Своє значення: " .. cur .. "…"), checked = not matched,
      fn = function()
        local btn, txt = hs.dialog.textPrompt(prompt, string.format("Від %s до %s", lo, hi), tostring(cur), "OK", "Скасувати")
        local v = tonumber(((txt or ""):gsub(",", ".")))
        if btn == "OK" and v then set({ [key] = math.max(lo, math.min(hi, v)) }) end
      end }
  end
  return items
end

local function seconds(values, auto)
  local o = {}
  if auto then o[#o + 1] = { 0, auto } end
  for _, v in ipairs(values) do o[#o + 1] = { v, (tostring(v):gsub("%.", ",")) .. " с" } end
  return o
end

function M.find()
  if not running() then sync() end
  hs.execute("/usr/bin/pkill -USR1 -x cursor-skin")
end

function M.center()
  local w = hs.window.focusedWindow()
  if not w then hs.alert.show("немає активного вікна", 0.6); return end
  local f = w:frame()
  hs.mouse.absolutePosition({ x = f.x + f.w / 2, y = f.y + f.h / 2 })
  hs.timer.doAfter(0.05, M.find)
end

function M.toggleSkin()
  set({ skin = not state.skin })
  hs.alert.show(state.skin and "свій курсор увімкнено" or "системний курсор", 0.6)
end

function M.toggleRing()
  set({ ring = not state.ring })
end

local function pick(key, values, label)
  local items = {}
  for _, v in ipairs(values) do
    items[#items + 1] = { title = label(v), checked = state[key] == v, fn = function() set({ [key] = v, skin = true }) end }
  end
  return items
end

local function sameColor(a, b)
  return type(a) == "string" and type(b) == "string" and a:sub(1, 1) == "#" and a:upper():sub(1, 7) == b:upper():sub(1, 7)
end

local function swatch(hex)
  return hs.image.imageFromASCII("1 . . . 2\n. . . . .\n. . . . .\n. . . . .\n4 . . . 3",
    { { fillColor = { hex = hex }, strokeColor = { white = 0.5 }, shouldClose = true } }):size({ w = 12, h = 12 })
end

-- specials: values other than colors shown first, e.g. { "rainbow", "Райдуга" }.
local function colorMenu(key, alpha, enablesSkin, extra, specials)
  local function apply(v)
    local patch = { [key] = v, skin = enablesSkin and true or state.skin }
    for k, x in pairs(extra or {}) do patch[k] = x end
    set(patch)
  end
  local items = {}
  for _, sp in ipairs(specials or {}) do
    items[#items + 1] = { title = sp[2], checked = state[key] == sp[1], fn = function() apply(sp[1]) end }
  end
  if specials then items[#items + 1] = { title = "-" } end
  for _, c in ipairs(COLORS) do
    local hex = c[2] .. (alpha or "")
    items[#items + 1] = { title = c[1], checked = sameColor(state[key], c[2]), image = swatch(c[2]), fn = function() apply(hex) end }
  end
  items[#items + 1] = { title = "-" }
  items[#items + 1] = { title = "Свій hex…", fn = function()
    local cur = state[key]
    local btn, txt = hs.dialog.textPrompt("Колір", "Hex, наприклад #FF8A00", (type(cur) == "string" and cur:sub(1, 1) == "#") and cur or "", "OK", "Скасувати")
    if btn == "OK" and txt:match("^#?%x%x%x%x%x%x%x?%x?$") then
      apply((txt:sub(1, 1) == "#") and txt or ("#" .. txt))
    end
  end }
  return items
end

local function chooseImage()
  local r = hs.dialog.chooseFileOrFolder("Картинка курсора (PNG, вістря в лівому верхньому куті)", HOME, true, false, false, { "png", "pdf", "tiff" })
  if r and r["1"] then set({ skin = true, shape = "image", image = r["1"], imageHotspot = { 0, 0 } }) end
end

local function menu()
  local shapes = {}
  for _, s in ipairs(SHAPES) do
    shapes[#shapes + 1] = { title = s[2], checked = state.shape == s[1], fn = function() set({ skin = true, shape = s[1] }) end }
  end
  shapes[#shapes + 1] = { title = "-" }
  shapes[#shapes + 1] = { title = "Своя картинка…", checked = state.shape == "image", fn = chooseImage }

  local fill = colorMenu("fill", nil, true)
  table.insert(fill, #fill - 1, { title = "Прозора, лише обводка", checked = state.fill == "#00000000", fn = function() set({ fill = "#00000000", skin = true }) end })

  local motion = {
    { title = "Поворот", menu = radio("turn", {
      { "off", "Без повороту" }, { "tilt", "Нахил: хитається, як маятник" }, { "compass", "Компас: дивиться туди, куди рухаєшся" } }, true) },
    { title = "Желе: тягнеться в русі, пружинить на зупинці", checked = state.jelly, fn = toggleFx("jelly") },
    { title = "Відскок на зупинці", checked = state.bounce, fn = toggleFx("bounce") },
    { title = "Розмиття в русі", checked = state.blur, fn = toggleFx("blur") },
    { title = "Супутник: кільце наздоганяє курсор", checked = state.follower, fn = toggleFx("follower") },
    { title = "-" },
    { title = "Струснути, щоб знайти (збільшує ×3)", checked = state.shakeFind, fn = toggle("shakeFind") },
  }

  local trail = radio("trail", { { "off", "Вимкнено" }, { "ghost", "Копії курсора" }, { "comet", "Комета" },
    { "ribbon", "Стрічка" }, { "neon", "Неон" }, { "dashes", "Пунктир" } }, true)
  trail[#trail + 1] = { title = "-" }
  trail[#trail + 1] = { title = "Довжина: " .. (tostring(state.trailSec):gsub("%.", ",")) .. " с",
    menu = numMenu("trailSec", seconds({ 0.2, 0.35, 0.5, 0.75, 1, 1.5, 2, 3, 5 }), "Довжина сліду, секунд", 0.1, 5) }
  trail[#trail + 1] = { title = "Товщина", menu = numMenu("trailWidth",
    { { 0.5, "Тонкий" }, { 1, "Звичайний" }, { 1.6, "Товстий" }, { 2.5, "Дуже товстий" } }, "Товщина сліду (1 = звичайний)", 0.3, 4) }
  trail[#trail + 1] = { title = "Колір сліду", menu = colorMenu("trailColor", nil, false, nil,
    { { "fill", "Як заливка курсора" }, { "rainbow", "Райдуга" } }) }

  local parts = radio("motionFx", { { "off", "Вимкнено" }, { "sparkles", "Зірочки" }, { "confetti", "Конфеті" },
    { "bubbles", "Бульбашки" }, { "snow", "Сніжинки" }, { "fire", "Вогонь" }, { "smoke", "Дим" },
    { "glitter", "Блискітки" }, { "waves", "Хвилі" }, { "pixels", "Пікселі" } }, true)
  parts[#parts + 1] = { title = "-" }
  parts[#parts + 1] = { title = "Скільки живуть: " .. ((tonumber(state.partSec) or 0) > 0 and ((tostring(state.partSec):gsub("%.", ",")) .. " с") or "авто"),
    menu = numMenu("partSec", seconds({ 0.3, 0.5, 1, 1.5, 2, 3, 5 }, "Авто (у кожних свій час)"), "Скільки живуть частинки, секунд", 0.2, 5) }
  parts[#parts + 1] = { title = "Кількість", menu = numMenu("partAmount",
    { { 0.5, "Мало" }, { 1, "Звичайно" }, { 1.8, "Багато" }, { 3, "Дуже багато" } }, "Кількість (1 = звичайно)", 0.2, 4) }
  parts[#parts + 1] = { title = "Розмір", menu = numMenu("partSize",
    { { 0.7, "Маленькі" }, { 1, "Звичайні" }, { 1.5, "Великі" }, { 2.2, "Дуже великі" } }, "Розмір (1 = звичайні)", 0.4, 3) }
  parts[#parts + 1] = { title = "Колір частинок", menu = colorMenu("partColor", nil, false, nil,
    { { "auto", "Авто (свій у кожних)" }, { "fill", "Як заливка курсора" }, { "rainbow", "Райдуга" } }) }

  local click = radio("clickFx", { { "ripple", "Хвиля" }, { "sparks", "Іскри" }, { "both", "Хвиля й іскри" },
    { "dot", "Крапка" }, { "thin", "Тонке коло" }, { "halo", "М'яке світіння" }, { "focus", "Фокус: коло стискається" },
    { "ticks", "Риски" }, { "echo", "Луна: два тонкі кола" } }, false, { ripples = true })
  table.insert(click, 1, { title = "Ефект на кліку", checked = state.ripples, fn = toggle("ripples") })
  table.insert(click, 2, { title = "-" })
  click[#click + 1] = { title = "-" }
  click[#click + 1] = { title = "Розмір", menu = numMenu("clickSize",
    { { 0.7, "Маленький" }, { 1, "Звичайний" }, { 1.5, "Великий" }, { 2.2, "Дуже великий" } }, "Розмір ефекту кліку (1 = звичайний)", 0.4, 3) }
  click[#click + 1] = { title = "Подвійний клік: більший ефект", checked = state.clickDouble, fn = toggle("clickDouble") }
  click[#click + 1] = { title = "Кільце утримання: заповнюється, поки тримаєш", checked = state.holdRing, fn = toggle("holdRing") }
  click[#click + 1] = { title = "Натиск: курсор стискається", checked = state.press, fn = toggleFx("press") }
  click[#click + 1] = { title = "Колір лівого кліку", menu = colorMenu("leftColor", "F2") }
  click[#click + 1] = { title = "Колір правого кліку", menu = colorMenu("rightColor", "F2") }
  local sounds = {}
  for _, sn in ipairs({ { "off", "Без звуку" }, { "Tink", "Тінь" }, { "Pop", "Поп" }, { "Bottle", "Пляшка" },
                        { "Morse", "Морзе" }, { "Purr", "Мурчання" }, { "Frog", "Жаба" } }) do
    sounds[#sounds + 1] = { title = sn[2], checked = (state.clickSound or "off") == sn[1], fn = function()
      set({ clickSound = sn[1] })
      local snd = sn[1] ~= "off" and hs.sound.getByName(sn[1])
      if snd then snd:volume(0.35); snd:play() end
    end }
  end
  click[#click + 1] = { title = "Звук кліку", menu = sounds }

  local look = {
    { title = "Сяйво", checked = state.glow, fn = toggleFx("glow") },
    { title = "Колір сяйва", menu = colorMenu("glowColor", "E6", true, { glow = true }) },
    { title = "Райдуга: колір переливається", checked = state.rainbow, fn = toggleFx("rainbow") },
  }

  local presets = {}
  for _, p in ipairs(PRESETS) do
    presets[#presets + 1] = { title = p[1], fn = function()
      local patch = {}
      if p[2].skin then for k, v in pairs(FX_OFF) do patch[k] = v end end
      for k, v in pairs(p[2]) do patch[k] = v end
      set(patch)
    end }
  end

  return {
    { title = "Свій курсор        ⌃⌥⌘K", checked = state.skin, fn = M.toggleSkin },
    { title = "Форма стрілки", menu = shapes },
    { title = "Обводка", menu = pick("outlineWidth", { 0, 1, 1.5, 2, 3, 4, 6, 8 }, function(v) return v == 0 and "як у системі" or ("+" .. v .. " pt") end) },
    { title = "Колір обводки", menu = colorMenu("outline", nil, true) },
    { title = "Заливка", menu = fill },
    { title = "Розмір", menu = pick("scale", { 1, 1.2, 1.25, 1.4, 1.5, 2, 3 }, function(v) return tostring(v) .. "×" end) },
    { title = "Тінь", checked = state.shadow, fn = toggle("shadow") },
    { title = "-" },
    { title = "Рух курсора", menu = motion },
    { title = "Слід", menu = trail },
    { title = "Частинки в русі", menu = parts },
    { title = "Колір і сяйво", menu = look },
    { title = "-" },
    { title = "Кільце навколо курсора   ⌃⌥⌘C", checked = state.ring, fn = M.toggleRing },
    { title = "Колір кільця", menu = colorMenu("ringColor", "E6") },
    { title = "Натискання", menu = click },
    { title = "Спалах при переході на інший екран", checked = state.screenFlash, fn = toggle("screenFlash") },
    { title = "Знайти курсор   ⌃⌥⌘F", fn = M.find },
    { title = "Курсор у центр вікна   ⌃⌥⌘M", fn = M.center },
    { title = "-" },
    { title = "Пресети", menu = presets },
    { title = "Видно на скріншотах завжди (з OBS і так видно)", checked = state.showInCaptures, fn = toggle("showInCaptures") },
    { title = "Відкрити конфіг", fn = function() hs.execute("/usr/bin/open -t '" .. CONF .. "'") end },
  }
end

local ICON = hs.image.imageFromASCII([[
1 . . . . . . . . .
. . . . . . . . . .
. . . . . . . . . .
. . . . . . . . . .
. . . . . . . . . .
. . . . . . . . . .
. . . . . . . . . .
. . . . . . . . . .
. . . . . . . . . .
. . . . . 6 . . . 7
. . . 3 . . . . . .
. . . . . . . . . .
. . . . . . . . . .
2 . . . . . . . . .
. . . . . . . 5 . .
. . . . . 4 . . . .
]], { { fillColor = { white = 0 }, strokeColor = { white = 0 }, shouldClose = true } })

load()
if not hs.fs.attributes(CONF) then save() else sync() end

M.bar = hs.menubar.new(true, "cursor-fx")
if M.bar then
  if ICON then M.bar:setIcon(ICON:size({ w = 12, h = 16 }), true) else M.bar:setTitle("◤") end
  M.bar:setTooltip("Курсор")
  M.menuItems = function() load(); return menu() end  -- also for checks from `hs -c`
  M.bar:setMenu(M.menuItems)
end

hs.hotkey.bind(HYPER, "K", M.toggleSkin)
hs.hotkey.bind(HYPER, "C", M.toggleRing)
hs.hotkey.bind(HYPER, "F", M.find)
hs.hotkey.bind(HYPER, "M", M.center)

M.menu, M.set = menu, set
_G.cursorFx = M
return M
