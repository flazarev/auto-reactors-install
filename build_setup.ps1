$ErrorActionPreference = 'Stop'
$encoding = [Text.UTF8Encoding]::new($false)
$output = [Text.StringBuilder]::new()

[void]$output.Append("local files = {`n")
foreach ($name in @('install.lua', 'fill.lua', 'config.lua')) {
    $source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot $name), $encoding).Replace("`r`n", "`n")
    $delimiter = '='
    while ($source.Contains("]$delimiter]")) {
        $delimiter += '='
    }
    [void]$output.Append("  [`"$name`"] = [$delimiter[`n$source]$delimiter],`n")
}
[void]$output.Append("}`n`n")
[void]$output.Append(@'
local fs = require("filesystem")
local root = "/home/reactor_installer"
if not fs.exists(root) then assert(fs.makeDirectory(root)) end
assert(fs.isDirectory(root), "Путь установки занят: " .. root)

local function hasLegacyConfig(path)
  local file = io.open(path, "rb")
  if not file then return false end
  local current = file:read("*a")
  file:close()
  if not current then return false end

  local legacy = files["config.lua"]
  for part, stock in pairs({core = 8, chamber = 48, support = 4}) do
    legacy = legacy:gsub("(  " .. part .. " = {.-\n    stock = )%d+,", function(prefix)
      return prefix .. stock .. ","
    end)
  end
  return current:gsub("\r\n", "\n") == legacy
end

local names = {"install.lua", "fill.lua"}
local config = root .. "/config.lua"
if not fs.exists(config) or hasLegacyConfig(config) then
  names[#names + 1] = "config.lua"
end

local index = 1
local staging = root .. "/.setup-" .. index
while fs.exists(staging) do
  index = index + 1
  staging = root .. "/.setup-" .. index
end
assert(fs.makeDirectory(staging))

local installed, backedUp = {}, {}
local ok, failure = pcall(function()
  for _, name in ipairs(names) do
    local file = assert(io.open(staging .. "/" .. name, "wb"))
    local saved, reason = file:write(files[name])
    if saved then saved, reason = file:flush() end
    file:close()
    assert(saved, "Не удалось записать " .. name .. " (" .. tostring(reason) .. ")")
  end

  for _, name in ipairs(names) do
    local destination = root .. "/" .. name
    if fs.exists(destination) then
      assert(not fs.isDirectory(destination), "Путь занят папкой: " .. destination)
      assert(fs.rename(destination, staging .. "/" .. name .. ".old"))
      backedUp[#backedUp + 1] = name
    end
    assert(fs.rename(staging .. "/" .. name, destination))
    installed[#installed + 1] = name
  end
end)

if not ok then
  for _, name in ipairs(installed) do
    assert(fs.remove(root .. "/" .. name), "Не удалось откатить установку. Резервные копии: " .. staging)
  end
  for _, name in ipairs(backedUp) do
    assert(fs.rename(staging .. "/" .. name .. ".old", root .. "/" .. name),
      "Не удалось восстановить файл. Резервные копии: " .. staging)
  end
end

for _, name in ipairs(names) do
  local path = staging .. "/" .. name .. (ok and ".old" or "")
  if fs.exists(path) then fs.remove(path) end
end
fs.remove(staging)
assert(ok, failure)

print("Проект установлен в " .. root)
print(root .. "/install.lua run")
print(root .. "/fill.lua run")
'@)
[void]$output.Append("`n")

$destination = Join-Path $PSScriptRoot 'setup.lua'
[IO.File]::WriteAllText($destination, $output.ToString().Replace("`r`n", "`n"), $encoding)
Write-Output $destination
