# diagnose_terminal.ps1
#
# Снимает с терминала факты, по которым видно, что именно он не принимает.
# Ничего не удаляет и не загружает: только GET-запросы и запись отчёта.
#
# Запуск (PowerShell на машине, которая видит терминал):
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\diagnose_terminal.ps1 -Token "<токен из Настроек>"
#
# Параметры:
#   -BaseUrl    адрес терминала            (по умолчанию http://192.168.1.103:4001)
#   -Token      токен из «Настроек» приложения
#   -ProductId  ID товара для счётчика     (по умолчанию 44)
#   -Code       один код в Base64 — тогда проверятся варианты запроса карточки
#   -OutDir     куда сложить отчёт         (по умолчанию .\terminal_report)

param(
  [string]$BaseUrl = 'http://192.168.1.103:4001',
  [string]$Token = '',
  [int]$ProductId = 44,
  [string]$Code = '',
  [int]$TimeoutSec = 180,
  [string]$OutDir = ''
)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

$base = $BaseUrl.TrimEnd('/')
if ([string]::IsNullOrWhiteSpace($OutDir)) {
  $OutDir = Join-Path (Get-Location) 'terminal_report'
}
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logPath = Join-Path $OutDir ("terminal_report-" + $stamp + ".txt")
$log = New-Object System.Collections.Generic.List[string]

function Say([string]$text) {
  Write-Host $text
  $log.Add($text) | Out-Null
}

function Save() {
  # Пишем отчёт после каждого раздела: если терминал оборвёт запрос, уже собранное
  # останется на диске.
  $log -join "`r`n" | Out-File -FilePath $logPath -Encoding UTF8
}

function Rule([string]$title) {
  Save
  Say ''
  Say ('=== ' + $title + ' ' + ('=' * [Math]::Max(0, 60 - $title.Length)))
}

$headers = @{}
if (-not [string]::IsNullOrWhiteSpace($Token)) {
  $headers['Authorization'] = 'Bearer ' + $Token.Trim()
}

function Call([string]$url, [string]$method = 'GET') {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    $r = Invoke-WebRequest -Uri $url -Method $method -UseBasicParsing -TimeoutSec $TimeoutSec `
         -Headers $headers -ErrorAction Stop
    $sw.Stop()
    return [pscustomobject]@{
      Status = [int]$r.StatusCode
      Ms = [int]$sw.ElapsedMilliseconds
      Body = [string]$r.Content
    }
  } catch {
    $sw.Stop()
    $resp = $_.Exception.Response
    if ($resp -ne $null) {
      $code = 0
      try { $code = [int]$resp.StatusCode } catch { $code = -2 }
      $text = ''
      try {
        $stream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream)
        $text = $reader.ReadToEnd()
        $reader.Close()
      } catch { $text = '' }
      return [pscustomobject]@{
        Status = $code
        Ms = [int]$sw.ElapsedMilliseconds
        Body = $text
      }
    }
    return [pscustomobject]@{
      Status = -1
      Ms = [int]$sw.ElapsedMilliseconds
      Body = [string]$_.Exception.Message
    }
  }
}

function Shorten([string]$text, [int]$max = 200) {
  if ($null -eq $text) { return '' }
  $one = ($text -replace '\s+', ' ').Trim()
  if ($one.Length -le $max) { return $one }
  return $one.Substring(0, $max) + '…'
}

function Show($tag, $res) {
  Say ("  {0,-28} HTTP {1,-4} {2,7} мс   {3}" -f $tag, $res.Status, $res.Ms, (Shorten $res.Body 160))
}

Say ('Отчёт: ' + $logPath)
Say ('Терминал: ' + $base)
Say ('Токен: ' + $(if ($headers.ContainsKey('Authorization')) { 'передан' } else { 'НЕ передан (часть запросов ответит 401)' }))
Say ('Товар: ' + $ProductId)

# ── 1. Отвечает ли терминал вообще ─────────────────────────────────────────
Rule '1. Связь'

$root = Call ($base + '/')
Show 'GET /' $root

if ($root.Status -gt 0 -and $root.Body.Length -gt 0) {
  $rootFile = Join-Path $OutDir 'root.html'
  $root.Body | Out-File -FilePath $rootFile -Encoding UTF8
  Say ('  тело сохранено: ' + $rootFile)
}

# ── 2. Ищем описание API: swagger или веб-интерфейс ───────────────────────
Rule '2. Описание API'

$specPaths = @(
  '/swagger/v1/swagger.json',
  '/swagger.json',
  '/v3/api-docs',
  '/v2/api-docs',
  '/openapi.json',
  '/api-docs',
  '/swagger/index.html',
  '/swagger-ui/index.html',
  '/docs'
)

$specFound = $null
foreach ($path in $specPaths) {
  $res = Call ($base + $path)
  Show $path $res
  if ($res.Status -eq 200 -and $res.Body.Length -gt 40) {
    if ($null -eq $specFound) { $specFound = $res.Body }
    $name = ($path -replace '[^A-Za-z0-9]+', '_').Trim('_')
    $file = Join-Path $OutDir ('spec' + $name + '.txt')
    $res.Body | Out-File -FilePath $file -Encoding UTF8
    Say ('  сохранено: ' + $file)
    if ($res.Body.StartsWith('{') -or $res.Body.StartsWith('[')) {
      Say '  >> это похоже на описание API — пришлите файл целиком, по нему видно все пути'
    }
  }
}

# ── 3. Все пути /v1/... из веб-интерфейса ─────────────────────────────────
Rule '3. Пути из веб-интерфейса'

$endpoints = New-Object System.Collections.Generic.List[string]
$jsSeen = 0

function Harvest([string]$text) {
  $found = [regex]::Matches($text, '[\"''](/v1/[A-Za-z0-9_\-/{}\.\*\?=&$]*)[\"'']')
  foreach ($m in $found) {
    $value = $m.Groups[1].Value
    if (-not $endpoints.Contains($value)) { $endpoints.Add($value) | Out-Null }
  }
}

if ($root.Status -gt 0 -and $root.Body.Length -gt 0) {
  Harvest $root.Body
  $srcs = [regex]::Matches($root.Body, '(?i)src\s*=\s*[\"'']([^\"'']+\.js[^\"'']*)[\"'']')
  foreach ($m in $srcs) {
    if ($jsSeen -ge 12) { break }
    $src = $m.Groups[1].Value
    if ($src.StartsWith('http')) { $url = $src }
    elseif ($src.StartsWith('/')) { $url = $base + $src }
    else { $url = $base + '/' + $src }
    $js = Call $url
    $jsSeen++
    Show ('js: ' + (Split-Path $src -Leaf)) $js
    if ($js.Status -eq 200) { Harvest $js.Body }
  }
}

if ($endpoints.Count -gt 0) {
  Say '  Найденные пути:'
  $sorted = $endpoints | Sort-Object
  foreach ($e in $sorted) { Say ('    ' + $e) }
} else {
  Say '  В веб-интерфейсе путей /v1/... не нашлось (его может не быть — это нормально).'
}

# ── 4. Счётчик: работает или нет ──────────────────────────────────────────
Rule '4. Счётчик свободных кодов'

$count = Call ($base + '/v1/honest-sign/codes/' + $ProductId + '/count')
Show ('счётчик по товару ' + $ProductId) $count

$countBad = Call ($base + '/v1/honest-sign/codes/0/count')
Show 'счётчик по товару 0' $countBad

# ── 5. История печати: сколько она думает ─────────────────────────────────
Rule '5. История печати (время ответа)'

$hist = '/v1/honest-sign/labeling-history'
$statuses = 'exportStatus=Ready&exportStatus=Cancelled&exportStatus=Locked'

$variants = @(
  @{ Name = 'take=50'; Url = $base + $hist + '?skip=0&take=50&' + $statuses },
  @{ Name = 'take=250'; Url = $base + $hist + '?skip=0&take=250&' + $statuses },
  @{ Name = 'take=1000'; Url = $base + $hist + '?skip=0&take=1000&' + $statuses },
  @{ Name = 'take=50 без фильтра'; Url = $base + $hist + '?skip=0&take=50' },
  @{ Name = 'take=50 через запятую'; Url = $base + $hist + '?skip=0&take=50&exportStatus=Ready,Cancelled,Locked' },
  @{ Name = 'take=50&skip=1000'; Url = $base + $hist + '?skip=1000&take=50&' + $statuses }
)

foreach ($v in $variants) {
  $res = Call $v.Url
  $note = ''
  if ($res.Body.Length -gt 0 -and $res.Body.StartsWith('[')) {
    try {
      $arr = $res.Body | ConvertFrom-Json
      $note = ' записей: ' + @($arr).Count
    } catch { $note = '' }
  }
  Say ("  {0,-24} HTTP {1,-4} {2,7} мс   {3}" -f $v.Name, $res.Status, $res.Ms, ($note + ' ' + (Shorten $res.Body 120)))
}

# ── 6. Карточка кода: какой вариант запроса терминал принимает ────────────
Rule '6. Запрос карточки кода'

if ([string]::IsNullOrWhiteSpace($Code)) {
  Say '  Код не передан — раздел пропущен.'
  Say '  Чтобы проверить: найдите любой код в Base64 и запустите'
  Say '    powershell -ExecutionPolicy Bypass -File .\diagnose_terminal.ps1 -Token "..." -Code "MDEwNDYzODI4..."'
} else {
  $raw = $Code.Trim()
  $encoded = [Uri]::EscapeDataString($raw)
  $urlSafe = ($raw -replace '\+', '-') -replace '/', '_'
  $urlSafe = $urlSafe.TrimEnd('=')
  $plain = ''
  try {
    $bytes = [Convert]::FromBase64String($raw)
    $plain = [Text.Encoding]::UTF8.GetString($bytes)
  } catch { $plain = '' }

  Say ('  Код: ' + (Shorten $raw 40))
  if ($plain.Length -gt 0) { Say ('  как текст: ' + (Shorten $plain 60)) }

  $cardVariants = @(
    @{ Name = 'как сейчас (path, escape)'; Url = $base + '/v1/honest-sign/codes/' + $encoded },
    @{ Name = 'path без escape'; Url = $base + '/v1/honest-sign/codes/' + $raw },
    @{ Name = 'path base64url'; Url = $base + '/v1/honest-sign/codes/' + $urlSafe },
    @{ Name = 'параметр ?code='; Url = $base + '/v1/honest-sign/codes?code=' + $encoded },
    @{ Name = 'товар + код'; Url = $base + '/v1/honest-sign/codes/' + $ProductId + '/' + $encoded },
    @{ Name = 'by-code'; Url = $base + '/v1/honest-sign/codes/by-code/' + $encoded },
    @{ Name = 'collection /codes'; Url = $base + '/v1/honest-sign/codes' },
    @{ Name = 'несуществующий код'; Url = $base + '/v1/honest-sign/codes/' + [Uri]::EscapeDataString('AAAAAAAAAAAAAAAAAAAAAA==') }
  )

  foreach ($v in $cardVariants) {
    $res = Call $v.Url
    Say ("  {0,-26} HTTP {1,-4} {2,7} мс   {3}" -f $v.Name, $res.Status, $res.Ms, (Shorten $res.Body 200))
  }
}

# ── Итог ──────────────────────────────────────────────────────────────────
Rule 'Готово'
Say ('  Отчёт: ' + $logPath)
Say '  Пришлите этот файл и, если нашлись, spec*.txt — по ним видно, какой запрос терминал не принимает.'

Save
