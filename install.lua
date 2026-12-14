local mode, startXArg, startZArg, yArg, configPath, runOption = ...
if configPath == "--rescan" and not runOption then
  configPath, runOption = nil, configPath
end
if mode == "run" and startXArg == "--rescan" and not startZArg then
  startXArg, runOption = nil, startXArg
end

local function integer(value, label, minimum, maximum)
  local number = tonumber(value)
  assert(number and number % 1 == 0 and number >= minimum and number <= maximum,
    label .. " — требуется целое число в допустимом диапазоне")
  return number
end

local function axisGroups(origin)
  return {
    {seam = origin + 16, offsets = {-2, 2}},
    {seam = origin + 48, offsets = {-2, 2}},
    {seam = origin + 64, offsets = {2}},
  }
end

local function layout(originX, originZ)
  local groups = {}
  local xGroups = axisGroups(originX)
  for row, zGroup in ipairs(axisGroups(originZ)) do
    local eastward = row % 2 == 1
    for column = 1, #xGroups do
      local xGroup = xGroups[eastward and column or #xGroups - column + 1]
      local group = {x = xGroup.seam, z = zGroup.seam, targets = {}}
      local columns = {}
      for _, offset in ipairs(xGroup.offsets) do
        if offset < 0 then columns[#columns + 1] = offset - 4 end
        columns[#columns + 1] = offset
        if offset > 0 then columns[#columns + 1] = offset + 4 end
      end
      for i = 1, #columns do
        local x = group.x + columns[eastward and i or #columns - i + 1]
        for j = 1, #zGroup.offsets do
          local zOffset = zGroup.offsets[i % 2 == 1 and j or #zGroup.offsets - j + 1]
          group.targets[#group.targets + 1] = {x = x, z = group.z + zOffset}
        end
      end
      groups[#groups + 1] = group
    end
  end
  return groups
end

local function appendRecord(path, record)
  local file, reason = io.open(path, "a")
  if not file then return nil, reason end
  -- Начальный перенос отделяет запись от строки, оборванной при выключении робота.
  local ok
  ok, reason = file:write("\n", record, "\n")
  -- Успешное закрытие в OpenOS может не возвращать значение.
  if ok then ok, reason = file:flush() end
  local _, closeReason = file:close()
  if closeReason then return nil, closeReason end
  return ok, reason
end

local function savedStart(path)
  local file = io.open(path, "r")
  if not file then return end
  local x, z, y
  for line in file:lines() do
    local sx, sz, sy = line:match("^park (%-?%d+) (%-?%d+) (%-?%d+)\tготово$")
    if not sx and line:match("\t%d+\tготово$") then
      -- Ранние версии хранили координаты старта в отметках установки.
      sx, sz, sy = line:match("^v1 (%-?%d+) (%-?%d+) (%-?%d+) ")
    end
    if sx then x, z, y = tonumber(sx), tonumber(sz), tonumber(sy) end
  end
  file:close()
  return x, z, y
end

local function createMover(robot, startX, startZ, travelY, stop)
  local x, height, z, facing = startX, travelY, startZ, 0
  local directionNames = {[0] = "восток", "юг", "запад", "север"}
  local mover = {}

  function mover.describe()
    return ("(%d, %d, %d), направление %s"):format(x, height, z, directionNames[facing])
  end

  function mover.step(action, message, detect)
    local waited = 0
    while true do
      local ok, reason = action()
      if ok then
        if waited > 0 then print("Проход свободен. Продолжаю маршрут.") end
        return
      end

      local obstacle = reason
      if detect and (not reason or reason == "impossible move") then
        local _, detected = detect()
        obstacle = detected
      end
      if not detect or obstacle ~= "entity" then
        stop(message .. (reason and " (" .. tostring(reason) .. ")" or ""))
      end

      repeat
        if waited % 10 == 0 then
          print("Сущность перекрыла проход. Жду на месте " .. mover.describe() .. ".")
        end
        os.sleep(1)
        waited = waited + 1
        local _, detected = detect()
      until detected ~= "entity"
    end
  end

  function mover.face(direction)
    if (direction - facing) % 4 == 3 then
      mover.step(robot.turnLeft, "Поворот не удался")
      facing = direction
    end
    while facing ~= direction do
      mover.step(robot.turnRight, "Поворот не удался")
      facing = (facing + 1) % 4
    end
  end

  function mover.moveTo(targetX, targetZ)
    if x ~= targetX then
      local delta = x < targetX and 1 or -1
      mover.face(delta == 1 and 0 or 2)
      while x ~= targetX do
        mover.step(robot.forward, "Шаг по X не удался", robot.detect)
        x = x + delta
      end
    end
    if z ~= targetZ then
      local delta = z < targetZ and 1 or -1
      mover.face(delta == 1 and 1 or 3)
      while z ~= targetZ do
        mover.step(robot.forward, "Шаг по Z не удался", robot.detect)
        z = z + delta
      end
    end
  end

  function mover.moveHeight(targetHeight)
    while height < targetHeight do
      mover.step(robot.up, "Не удалось подняться", robot.detectUp)
      height = height + 1
    end
    while height > targetHeight do
      mover.step(robot.down, "Не удалось опуститься", robot.detectDown)
      height = height - 1
    end
  end

  function mover.park()
    mover.moveTo(startX, startZ)
    mover.face(0)
  end

  return mover
end

local function usage()
  print("install.lua plan [X Z Y]")
  print("install.lua probe [СЛОТ]")
  print("install.lua run [--rescan]")
  print("install.lua run X Z Y [ПУТЬ_К_CONFIG.LUA] [--rescan]")
  print("X и Z — координаты робота в северо-западном чанке, Y — высота корпусов")
  print("Для run поставь робота на Y+2 лицом на восток (+X), МЭ-интерфейс сзади")
end

if mode ~= "plan" and mode ~= "probe" and mode ~= "run" and mode ~= "layout" then
  usage()
  return
end

configPath = configPath or "/home/reactor_installer/config.lua"
local progressPath = (configPath:match("^(.*/)") or "") .. "progress.log"
local groups, startX, startZ, y, travelY
local usingSaved = not (startXArg or startZArg or yArg)

local function rememberStart()
  if usingSaved then return end
  local oldX, oldZ, oldY = savedStart(progressPath)
  if oldX == startX and oldZ == startZ and oldY == y then return end
  local saved, reason = appendRecord(progressPath, ("park %d %d %d\tготово"):format(startX, startZ, y))
  if not saved then print("Не удалось запомнить стартовую точку (" .. tostring(reason) .. ")") end
end

if mode ~= "probe" then
  if usingSaved then
    startXArg, startZArg, yArg = savedStart(progressPath)
    assert(startXArg, "Стартовая точка ещё не сохранена. Один раз укажи X Z Y при запуске")
  end
  startX = integer(startXArg, "X", -30000000, 30000000)
  startZ = integer(startZArg, "Z", -30000000, 30000000)
  y = integer(yArg, "Y", 2, 253)
  travelY = y + 2
  local originX = math.floor(startX / 16) * 16
  local originZ = math.floor(startZ / 16) * 16
  groups = layout(originX, originZ)
  if mode == "layout" then
    return {groups = groups, startX = startX, startZ = startZ, y = y, travelY = travelY,
      createMover = createMover, usingSaved = usingSaved, rememberStart = rememberStart}
  end
  if usingSaved then print("Беру стартовую точку из progress.log.") end
  print(("Старт робота (%d, %d, %d), лицом на восток (+X)"):format(startX, travelY, startZ))
  print(("Площадка X %d..%d, Z %d..%d, высота корпусов %d")
    :format(originX, originX + 79, originZ, originZ + 79, y))
end

if mode == "plan" then
  local number = 0
  for i, group in ipairs(groups) do
    print(("Стык %d (X=%d, Z=%d), реакторов %d"):format(i, group.x, group.z, #group.targets))
    for _, target in ipairs(group.targets) do
      number = number + 1
      print(("%2d. (%d, %d, %d), чанк (%d, %d)")
        :format(number, target.x, y, target.z, math.floor(target.x / 16), math.floor(target.z / 16)))
    end
  end
  print(("Всего %d корпусов и %d камер, по шесть камер на корпус"):format(number, number * 6))
  return
end

local component = require("component")
assert(component.isAvailable("robot"), "Выполни эту команду на роботе")
assert(component.isAvailable("geolyzer"), "На роботе нужен геолайзер")
assert(component.isAvailable("inventory_controller"), "На роботе нужен контроллер инвентаря")
local robot = require("robot")
local sides = require("sides")
local inventory = component.inventory_controller
local geolyzer = component.geolyzer

if mode == "probe" then
  local slot = startXArg and integer(startXArg, "Слот", 1, robot.inventorySize()) or robot.select()
  local stack = inventory.getStackInInternalSlot(slot)
  if stack then
    print(("Слот %d, ITEM DAMAGE = %s %s, штук %d"):format(slot, stack.name, tostring(stack.damage), stack.size))
  else
    print(("Слот %d пуст"):format(slot))
  end
  local block, reason = geolyzer.analyze(sides.down)
  assert(block and block.name, reason or "Геолайзер не прочитал блок снизу")
  print(("Снизу BLOCK META = %s %s"):format(block.name, tostring(block.metadata)))
  return
end

assert(not runOption or runOption == "--rescan", "Неизвестный параметр запуска: " .. tostring(runOption))
local config = dofile(configPath)
local slots = robot.inventorySize()
local toolSlot = integer(config.toolSlot, "Слот кирки", 1, slots)
for _, key in ipairs({"core", "chamber", "support"}) do
  local part = config[key]
  assert(type(part) == "table" and type(part.item) == "string" and type(part.block) == "string"
    and part.item ~= "minecraft:air" and part.block ~= "minecraft:air", "Проверь ID в config." .. key)
  part.damage = integer(part.damage, key .. ".damage", 0, 32767)
  part.meta = integer(part.meta, key .. ".meta", 0, 15)
  part.stock = integer(part.stock, key .. ".stock", 1, 4096)
end
local parts = {config.core, config.chamber, config.support}
for i, part in ipairs(parts) do
  for j = 1, i - 1 do
    local other = parts[j]
    assert(part.item ~= other.item or part.damage ~= other.damage, "Детали должны различаться в инвентаре")
    assert(part.block ~= other.block or part.meta ~= other.meta, "Установленные детали должны различаться")
  end
end

local mover, stopReason

local function stop(message)
  stopReason = message .. ". Робот " .. mover.describe()
  error(stopReason, 0)
end

mover = createMover(robot, startX, startZ, travelY, stop)
local step, face, moveTo, moveHeight, park = mover.step, mover.face, mover.moveTo, mover.moveHeight, mover.park

local function matchesItem(stack, part)
  return stack and stack.name == part.item and stack.damage == part.damage and stack.size > 0
end

local function inventoryStock(part, ignoredSlot)
  local count, found, partialSlot, freeSlot, space = 0
  for slot = 1, slots do
    if slot ~= toolSlot and slot ~= ignoredSlot then
      local stack = inventory.getStackInInternalSlot(slot)
      if matchesItem(stack, part) then
        count = count + stack.size
        found = found or slot
        local room = robot.space(slot)
        if not partialSlot and room > 0 then partialSlot, space = slot, room end
      elseif not stack then
        freeSlot = freeSlot or slot
      end
    end
  end
  return count, found, partialSlot or freeSlot, space
end

local function selectSlot(slot)
  if robot.select(slot) ~= slot then stop("Не удалось выбрать слот " .. slot) end
end

local function refill()
  face(2)
  local size = inventory.getInventorySize(sides.front)
  if not size then
    face(0)
    stop("МЭ-интерфейс за стартовой точкой не доступен как инвентарь")
  end
  for _, part in ipairs(parts) do
    local count, _, destination, space = inventoryStock(part)
    for source = 1, size do
      while destination and count < part.stock do
        local stack = inventory.getStackInSlot(sides.front, source)
        if not matchesItem(stack, part) then break end
        local amount = math.min(part.stock - count, stack.size, space or stack.maxSize or 1)
        selectSlot(destination)
        if not inventory.suckFromSlot(sides.front, source, amount) then break end
        local previous = count
        count, _, destination, space = inventoryStock(part)
        if count <= previous then break end
      end
      if count >= part.stock or not destination then break end
    end
  end
  face(0)
end

local function approach(access)
  moveTo(access.x, access.entryZ or access.z)
  moveHeight(access.y)
  moveTo(access.x, access.z)
  face(access.facing or 0)
end

local function leave(access)
  moveTo(access.x, access.entryZ or access.z)
  moveHeight(travelY)
end

local function readBlock(access)
  local block, reason = geolyzer.analyze(access.front and sides.front or sides.down)
  if not block or not block.name then stop(reason or "Геолайзер не прочитал целевой блок") end
  return block
end

local function matchesBlock(block, part)
  return block.name == part.block and block.metadata == part.meta
end

local function occupied(block, label)
  stop(("%s. Целевая клетка занята блоком %s (%s)"):format(label, block.name, tostring(block.metadata)))
end

local function supplySlot(part, access)
  local _, slot = inventoryStock(part)
  if slot then return slot end
  leave(access)
  park()
  print(("Пополнение у МЭ-интерфейса, нужен %s (%d)"):format(part.item, part.damage))
  for attempt = 1, 3 do
    refill()
    _, slot = inventoryStock(part)
    if slot then
      approach(access)
      return slot, true
    end
    if attempt < 3 then os.sleep(1) end
  end
  stop(("Не удалось забрать %s (%d). Проверь запас в интерфейсе и свободные слоты")
    :format(part.item, part.damage))
end

local function isPickaxe(stack)
  if not stack then return false end
  if config.pickaxeItem then return stack.name == config.pickaxeItem end
  local name, label = (stack.name or ""):lower(), stack.label or ""
  return name:find("pickaxe", 1, true) or label:lower():find("pickaxe", 1, true)
    or label:find("кирка", 1, true) or label:find("Кирка", 1, true)
end

local function findPickaxe()
  if isPickaxe(inventory.getStackInInternalSlot(toolSlot)) then return toolSlot end
  for slot = 1, slots do
    if slot ~= toolSlot and isPickaxe(inventory.getStackInInternalSlot(slot)) then return slot end
  end

  -- Контроллер видит экипированный инструмент после обмена с внутренним слотом.
  selectSlot(toolSlot)
  step(inventory.equip, "Не удалось проверить экипированный инструмент")
  local equipped = isPickaxe(inventory.getStackInInternalSlot(toolSlot))
  step(inventory.equip, "Не удалось восстановить экипированный инструмент")
  if not equipped then stop("Кирка не найдена. Положи кирку во внутренний слот или экипируй её") end
end

local function breakSupport(access)
  local pickaxeSlot = findPickaxe()
  local previousTool
  if pickaxeSlot then
    selectSlot(pickaxeSlot)
    step(inventory.equip, "Не удалось экипировать кирку")
    previousTool = inventory.getStackInInternalSlot(pickaxeSlot)
  end
  local ok, swung, reason = pcall(robot.swing, sides.front)
  if pickaxeSlot then
    if not previousTool and matchesItem(inventory.getStackInInternalSlot(pickaxeSlot), config.support) then
      local _, _, destination = inventoryStock(config.support, pickaxeSlot)
      if destination then robot.transferTo(destination) end
    end
    step(inventory.equip, "Не удалось вернуть кирку в слот " .. pickaxeSlot)
  end
  if not ok then stop(tostring(swung)) end
  if not swung then stop("Не удалось сломать опору (" .. tostring(reason) .. ")") end
  if readBlock(access).name ~= "minecraft:air" then stop("После удара опора осталась на месте") end
end

local function ensureBlock(access, part, replaceSupport)
  approach(access)
  local block = readBlock(access)
  if matchesBlock(block, part) then
    leave(access)
    return false
  end
  if block.name ~= "minecraft:air" and not (replaceSupport and matchesBlock(block, config.support)) then
    occupied(block, access.label)
  end

  local slot, resupplied = supplySlot(part, access)
  if resupplied then
    block = readBlock(access)
    if matchesBlock(block, part) then
      leave(access)
      return false
    end
  end
  if replaceSupport and matchesBlock(block, config.support) then
    breakSupport(access)
  elseif block.name ~= "minecraft:air" then
    occupied(block, access.label)
  end

  selectSlot(slot)
  if access.front then
    step(function() return robot.place(sides.up, true) end, "Не удалось поставить " .. access.label)
  else
    local faceToClick = access.facing and sides.front or sides.down
    step(function() return robot.placeDown(faceToClick, true) end, "Не удалось поставить " .. access.label)
  end
  block = readBlock(access)
  if not matchesBlock(block, part) then
    stop(("Проверка установки (%s) не прошла, найден %s (%s)")
      :format(access.label, block.name, tostring(block.metadata)))
  end
  leave(access)
  return true
end

local sideChambers = {
  {dx = 1, dz = 0, facing = 2, label = "восточную камеру"},
  {dx = 0, dz = 1, facing = 3, label = "южную камеру"},
  {dx = -1, dz = 0, facing = 0, label = "западную камеру"},
  {dx = 0, dz = -1, facing = 1, label = "северную камеру"},
}

local function assemble(target)
  local tx, tz = target.x, target.z
  local top = {x = tx, z = tz, y = travelY, label = "верхнюю камеру"}
  moveTo(tx, tz)
  local cover = readBlock(top)
  if matchesBlock(cover, config.chamber) then return false end
  if cover.name ~= "minecraft:air" then occupied(cover, top.label) end

  local core = {x = tx, z = tz, y = y + 1, label = "корпус"}
  local support = {x = tx, z = tz, y = y, label = "временную опору"}
  local bottom = {x = tx + 1, z = tz, entryZ = tz + 1, y = y - 1, facing = 2, front = true,
    label = "нижнюю камеру"}

  approach(core)
  local block = readBlock(core)
  leave(core)
  local changed = false
  if block.name == "minecraft:air" then
    ensureBlock(support, config.support)
    changed = ensureBlock(core, config.core)
  elseif not matchesBlock(block, config.core) then
    occupied(block, core.label)
  end

  changed = ensureBlock(bottom, config.chamber, true) or changed
  for _, side in ipairs(sideChambers) do
    local access = {x = tx + side.dx, z = tz + side.dz, y = y + 1, facing = side.facing, label = side.label}
    changed = ensureBlock(access, config.chamber) or changed
  end
  return ensureBlock(top, config.chamber) or changed
end

local route = {}
for _, group in ipairs(groups) do
  for _, target in ipairs(group.targets) do route[#route + 1] = target end
end

local progressKey = ("v1 %d %d %d %q %d %q %d"):format(startX, startZ, y,
  config.core.block, config.core.meta, config.chamber.block, config.chamber.meta)

local function loadProgress()
  local file = io.open(progressPath, "r")
  if not file then return 0 end
  local completed = 0
  for line in file:lines() do
    local key, number = line:match("^(.-)\t(%d+)\tготово$")
    local count = tonumber(number)
    if key == progressKey and count <= #route then completed = count end
  end
  file:close()
  return completed
end

local function saveProgress(completed)
  return appendRecord(progressPath, ("%s\t%d\tготово"):format(progressKey, completed))
end

local function recordProgress(completed)
  local saved, reason = saveProgress(completed)
  if not saved then
    print("Не удалось записать progress.log (" .. tostring(reason) .. "). Сборка продолжается. "
      .. "Для полной проверки при следующем запуске добавь --rescan.")
  end
  return saved
end

local function run()
  local completed, saving = 0, true
  if runOption == "--rescan" then
    saving = recordProgress(0)
  else
    completed = loadProgress()
  end
  if completed == #route then
    rememberStart()
    print(("По сохранённому прогрессу все %d реакторов готовы. Для проверки площадки запусти run с --rescan.")
      :format(completed))
    return
  end
  if completed > 0 then
    print(("Сохранено готовых реакторов %d/%d. Продолжаю с %d-го."):format(completed, #route, completed + 1))
  end
  refill()
  rememberStart()
  local assembled, existing = 0, 0
  for i = completed + 1, #route do
    local target = route[i]
    local changed = assemble(target)
    if changed then assembled = assembled + 1 else existing = existing + 1 end
    print(("Реактор %d/%d (%d, %d, %d) %s"):format(i, #route, target.x, y, target.z,
      changed and "собран или достроен" or "уже собран, пропускаю"))
    if saving then saving = recordProgress(i) end
  end
  park()
  print(("Готово. По сохранённому прогрессу %d, найдено собранных %d, собрано или достроено %d. Робот на старте.")
    :format(completed, existing, assembled))
end

local ok, reason = pcall(run)
if not ok then
  if not stopReason or reason ~= stopReason then error(reason, 0) end
  io.stderr:write(stopReason, "\n")
  return false, stopReason
end
