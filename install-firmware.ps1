# install-firmware.ps1 - скачать прошивку из архива/зеркала в firmware\<platform>\<версия>.zip
#
#   .\install-firmware.ps1                 # меню: платформа -> версия
#   .\install-firmware.ps1 -List           # только список платформ
#   .\install-firmware.ps1 -Platform yandexmicro -Version 0.369.1.46.4778262442.20261013.297
#
# Источник по умолчанию — архив yse-firmware (GitHub Releases: index.json + сборки)
# + доп. каталог iot-quasar-dataset + firmware\catalog.json (проверенные сборки и зеркала).
# Старое HTML-зеркало: .\install-firmware.ps1 -Mirror http://host:port
param(
    [string]$Platform,
    [string]$Version,
    [switch]$List,
    [string]$Mirror = "",
    [string]$Catalog = "https://github.com/Marker284/yse-firmware/releases/download/pool-2026/index.json",
    [string]$CatalogExtra = "https://huggingface.co/datasets/vypivshiy/iot-quasar-dataset/resolve/main/catalog.json"
)
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Test-Archive([string]$Path) {
    try {
        $fs = [IO.File]::OpenRead($Path)
        try {
            $b = New-Object byte[] 6
            $n = $fs.Read($b, 0, 6)
            if ($n -lt 2) { return $false }
            # ZIP (PK)
            if ($b[0] -eq 0x50 -and $b[1] -eq 0x4B) { return $true }
            # cpio newc/SWUpdate (070701/070702)
            $magic = [Text.Encoding]::ASCII.GetString($b, 0, $n)
            if ($magic -eq "070701" -or $magic -eq "070702") { return $true }
            # xz (сборка Мини 1: FD 37 7A 58 5A 00)
            if ($n -ge 6 -and $b[0] -eq 0xFD -and $b[1] -eq 0x37 -and $b[2] -eq 0x7A -and
                $b[3] -eq 0x58 -and $b[4] -eq 0x5A -and $b[5] -eq 0x00) { return $true }
            return $false
        } finally { $fs.Close() }
    } catch { return $false }
}

function Get-Text([string]$Url, [int]$Timeout = 30) {
    $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $Timeout
    $c = $r.Content
    # GitHub Releases отдаёт application/octet-stream -> Content как byte[]
    if ($c -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($c) }
    return [string]$c
}

function Get-Links([string]$Url) {
    $html = Get-Text $Url 30
    [regex]::Matches($html, 'href="([^"]+)/"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object
}

function Get-VersionKey([string]$v) {
    # каждое число -> 10 цифр, чтобы строковая сортировка была числовой
    ($v -split '\.' | ForEach-Object {
        $n = 0
        if ([int]::TryParse($_, [ref]$n)) { $n.ToString("D10") } else { "0000000000" }
    }) -join ""
}

function Add-CatEntry([hashtable]$map, [string]$p, [string]$v, [hashtable]$it) {
    if (-not $map.ContainsKey($p)) { $map[$p] = @{} }
    if ($map[$p].ContainsKey($v)) {
        $cur = $map[$p][$v]
        $cur.urls = @(@($cur.urls) + @($it.urls) | Select-Object -Unique)
        if ($it.verified) { $cur.verified = $true }
        if ($null -eq $cur.size) { $cur.size = $it.size }
        if ($null -eq $cur.crc32) { $cur.crc32 = $it.crc32 }
        if (-not $cur.sha256) { $cur.sha256 = $it.sha256 }
    } else {
        $map[$p][$v] = $it
    }
}

$Base = Split-Path -Parent $PSCommandPath
$FwRoot = Join-Path $Base "firmware"
$CatalogBase = $Catalog -replace '/[^/]+$', ''
$CatalogExtraBase = $CatalogExtra -replace '/[^/]+$', ''
$plats = @()
$catalogMap = @{}

if ($Mirror) {
    $plats = @(Get-Links "$Mirror/")
} else {
    # 1) основной каталог (yse-firmware: объект по платформам; HF dataset: массив)
    try {
        $raw = Get-Text $Catalog 30
        $parsed = $raw | ConvertFrom-Json
    } catch {
        Write-Host "[!] не скачал каталог: $Catalog — беру локальный firmware\catalog.json"
        $parsed = $null
    }
    if ($parsed) {
        if ($parsed -is [System.Array]) {
            foreach ($e in $parsed) {
                if (-not $e.platform -or -not $e.version) { continue }
                $p = [string]$e.platform
                $v = [string]$e.version
                $urls = @()
                if ($e.relative_path) { $urls += "$CatalogBase/$($e.relative_path)" }
                if ($e.official_s3_url) { $urls += [string]$e.official_s3_url }
                if ($e.official_cdn_url) { $urls += [string]$e.official_cdn_url }
                $pl = $e.check_updates_payload
                if ($pl) {
                    if ($pl.downloadUrl) { $urls += [string]$pl.downloadUrl }
                    if ($pl.fallbackUrl) { $urls += [string]$pl.fallbackUrl }
                }
                $urls = @($urls | Where-Object { $_ } | Select-Object -Unique)
                if ($urls.Count -eq 0) { continue }
                Add-CatEntry $catalogMap $p $v @{
                    version  = $v
                    filename = $(if ($e.filename) { [string]$e.filename } else { "$v.zip" })
                    size     = $e.size
                    crc32    = $e.crc32
                    sha256   = $e.sha256
                    verified = [bool]$e.verified
                    urls     = $urls
                }
            }
        } else {
            foreach ($prop in $parsed.PSObject.Properties) {
                $x = $prop.Value
                if (-not $x -or -not $x.version) { continue }
                $p = [string]$(if ($x.platform) { $x.platform } else { $prop.Name })
                $v = [string]$x.version
                $urls = @()
                if ($x.mirrored) { $urls += ("{0}/{1}__{2}.zip" -f $CatalogBase, $p, $v) }
                foreach ($u in @($x.official)) { if ($u) { $urls += [string]$u } }
                if ($x.url) { $urls += [string]$x.url }
                if ($x.official_s3_url) { $urls += [string]$x.official_s3_url }
                if ($x.official_cdn_url) { $urls += [string]$x.official_cdn_url }
                $pl = $x.check_updates_payload
                if ($pl) {
                    if ($pl.downloadUrl) { $urls += [string]$pl.downloadUrl }
                    if ($pl.fallbackUrl) { $urls += [string]$pl.fallbackUrl }
                }
                if ($x.downloadUrl) { $urls += [string]$x.downloadUrl }
                if ($x.fallbackUrl) { $urls += [string]$x.fallbackUrl }
                $urls = @($urls | Where-Object { $_ } | Select-Object -Unique)
                if ($urls.Count -eq 0) { continue }
                Add-CatEntry $catalogMap $p $v @{
                    version  = $v
                    filename = $(if ($x.filename) { [string]$x.filename } else { "$v.zip" })
                    size     = $x.size
                    crc32    = $x.crc32
                    sha256   = $x.sha256
                    verified = [bool]$x.verified
                    urls     = $urls
                }
            }
        }
    }
    # 2) доп. каталог (HF dataset) — если доступен
    if ($CatalogExtra) {
        try {
            $raw2 = Get-Text $CatalogExtra 20
            $parsed2 = $raw2 | ConvertFrom-Json
            if ($parsed2 -is [System.Array]) {
                foreach ($e in $parsed2) {
                    if (-not $e.platform -or -not $e.version) { continue }
                    $p = [string]$e.platform
                    $v = [string]$e.version
                    $urls = @()
                    if ($e.relative_path) { $urls += "$CatalogExtraBase/$($e.relative_path)" }
                    if ($e.official_s3_url) { $urls += [string]$e.official_s3_url }
                    if ($e.official_cdn_url) { $urls += [string]$e.official_cdn_url }
                    $pl = $e.check_updates_payload
                    if ($pl) {
                        if ($pl.downloadUrl) { $urls += [string]$pl.downloadUrl }
                        if ($pl.fallbackUrl) { $urls += [string]$pl.fallbackUrl }
                    }
                    $urls = @($urls | Where-Object { $_ } | Select-Object -Unique)
                    if ($urls.Count -eq 0) { continue }
                    Add-CatEntry $catalogMap $p $v @{
                        version  = $v
                        filename = $(if ($e.filename) { [string]$e.filename } else { "$v.zip" })
                        size     = $e.size
                        crc32    = $e.crc32
                        sha256   = $e.sha256
                        verified = [bool]$e.verified
                        urls     = $urls
                    }
                }
            }
        } catch { }
    }
    # 3) проверенные сборки и альтернативные зеркала поверх каталога
    $ovPath = Join-Path $FwRoot "catalog.json"
    if (Test-Path $ovPath) {
        try {
            $ov = Get-Content -Raw -Encoding UTF8 $ovPath | ConvertFrom-Json
            foreach ($pp in $ov.PSObject.Properties) {
                $p = [string]$pp.Name
                foreach ($vp in $pp.Value.PSObject.Properties) {
                    $v = [string]$vp.Name
                    $o = $vp.Value
                    $urls = @($o.urls | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -Unique)
                    Add-CatEntry $catalogMap $p $v @{
                        version  = $v
                        filename = $(if ($o.filename) { [string]$o.filename } else { "$v.zip" })
                        size     = $o.size
                        crc32    = $o.crc32
                        sha256   = $(if ($o.sha256) { [string]$o.sha256 } else { $null })
                        verified = [bool]$o.verified
                        urls     = $urls
                    }
                }
            }
        } catch { Write-Host "[!] не прочитал firmware\catalog.json: $($_.Exception.Message)" }
    }
    $plats = @($catalogMap.Keys | Sort-Object)
}

if ($List) {
    if ($Mirror) { Write-Host "Зеркало: $Mirror" } else { Write-Host "Каталог: $Catalog" }
    Write-Host "Платформы:"
    $plats | ForEach-Object { Write-Host "  - $_" }
    exit 0
}

# -Platform 3 — номер из меню
if ($Platform -match '^[0-9]+$') {
    $pi = [int]$Platform
    if ($pi -lt 1 -or $pi -gt $plats.Count) { Write-Host "[!] нет платформы с таким номером"; exit 1 }
    $Platform = $plats[$pi - 1]
}

if (-not $Platform) {
    if ($plats.Count -eq 0) {
        if ($Mirror) { Write-Host "[!] не получил список платформ с $Mirror" }
        else { Write-Host "[!] не получил список платформ из каталога" }
        exit 1
    }
    if ($Mirror) { Write-Host "Зеркало: $Mirror" } else { Write-Host "Каталог: $Catalog" }
    Write-Host "Выбери платформу:"
    for ($i = 0; $i -lt $plats.Count; $i++) { Write-Host ("  {0,2}) {1}" -f ($i + 1), $plats[$i]) }
    $ans = Read-Host "Номер (Enter = yandexmicro)"
    if ([string]::IsNullOrWhiteSpace($ans)) { $Platform = "yandexmicro" }
    else {
        $idx = 0
        if (-not [int]::TryParse($ans, [ref]$idx) -or $idx -lt 1 -or $idx -gt $plats.Count) {
            Write-Host "[!] нет такой платформы"; exit 1
        }
        $Platform = $plats[$idx - 1]
    }
}
Write-Host "[*] платформа: $Platform"
$FwDir = Join-Path $FwRoot $Platform
New-Item -ItemType Directory -Force -Path $FwDir | Out-Null

if ($Mirror) {
    $versions = @(Get-Links "$Mirror/$Platform/")
    if ($versions.Count -eq 0) { Write-Host "[!] нет версий в $Mirror/$Platform/"; exit 1 }
    $versions = @($versions | Sort-Object -Property @{Expression={ (Get-VersionKey $_) }} -Descending)
} else {
    if ($catalogMap.ContainsKey($Platform)) {
        $versions = @($catalogMap[$Platform].Keys | Sort-Object -Property @{Expression={ (Get-VersionKey ([string]$_)) }} -Descending)
    } else {
        $versions = @()
    }
    if ($versions.Count -eq 0) { Write-Host "[!] нет версий для $Platform в каталоге"; exit 1 }
}

$known = @{
    "yandexmicro" = "0.369.1.46.4778262442.20261013.297"
    "yandexmini"  = "1.305.4.16.3237824040.20250721"
    "yandexmini_2" = "0.369.1.46.4778262943.20261013.299"
}
$knownVersion = $known[$Platform]

# -Version 5 — номер из списка
if ($Version -match '^[0-9]+$') {
    $vi = [int]$Version
    if ($vi -lt 1 -or $vi -gt $versions.Count) { Write-Host "[!] нет версии с таким номером"; exit 1 }
    $Version = [string]$versions[$vi - 1]
}

if (-not $Version) {
    Write-Host "Выбери версию (сверху новые):"
    for ($i = 0; $i -lt $versions.Count; $i++) {
        $vstr = [string]$versions[$i]
        $isVerified = $false
        if ($knownVersion -and $vstr -eq $knownVersion) { $isVerified = $true }
        elseif (-not $Mirror -and $catalogMap.ContainsKey($Platform) -and $catalogMap[$Platform].ContainsKey($vstr)) {
            if ($catalogMap[$Platform][$vstr].verified) { $isVerified = $true }
        }
        $mark = $(if ($isVerified) { "   <-- проверено (ADB работает)" } else { "" })
        Write-Host ("  {0,2}) {1}{2}" -f ($i + 1), $vstr, $mark)
    }
    $ans = Read-Host "Номер (Enter = самая новая)"
    if ([string]::IsNullOrWhiteSpace($ans)) { $Version = [string]$versions[0] }
    else {
        $idx = 0
        if (-not [int]::TryParse($ans, [ref]$idx) -or $idx -lt 1 -or $idx -gt $versions.Count) {
            Write-Host "[!] нет такой версии"; exit 1
        }
        $Version = [string]$versions[$idx - 1]
    }
}

$expCrc = $null
$expSha = $null
if ($Mirror) {
    $url = "$Mirror/$Platform/$Version"
    Write-Host "[*] версия:    $Version"
    $meta = $null
    try {
        $metaRaw = Get-Text "$url/metadata.json" 30
        $meta = $metaRaw | ConvertFrom-Json
    } catch {
        Write-Host "[!] metadata.json не найден, продолжу без него"
    }
    $urls = @("$url/update.zip")
    if ($meta) {
        if ($meta.version -and "$($meta.version)" -ne "$Version") {
            Write-Host "[!] внимание: в metadata.json версия $($meta.version), а папка $Version"
        }
        if ($meta.downloadUrl) { $urls += [string]$meta.downloadUrl }
        if ($meta.fallbackUrl) { $urls += [string]$meta.fallbackUrl }
        $expCrc = $meta.crc32
    }
    $urls = @($urls | Select-Object -Unique)
    $note = "скачано install-firmware.ps1 с $Mirror"
} else {
    $entry = $null
    if ($catalogMap.ContainsKey($Platform) -and $catalogMap[$Platform].ContainsKey($Version)) {
        $entry = $catalogMap[$Platform][$Version]
    }
    if (-not $entry) { Write-Host "[!] нет версии $Version для $Platform в каталоге"; exit 1 }
    Write-Host "[*] версия:    $Version"
    $urls = @($entry.urls)
    $expCrc = $entry.crc32
    $expSha = $entry.sha256
    $note = "скачано install-firmware.ps1 из каталога $Catalog"
}

$tmp = Join-Path $env:TEMP ("fw-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$zipPath = Join-Path $tmp "update.zip"

$size = 0
$ok = $false
foreach ($u in $urls) {
    Write-Host "[*] качаю:     $u"
    try {
        if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
        Invoke-WebRequest -Uri $u -UseBasicParsing -OutFile $zipPath -TimeoutSec 900
        if (Test-Path $zipPath) { $size = (Get-Item $zipPath).Length }
        if ($size -gt 1000000 -and (Test-Archive $zipPath)) { $ok = $true; break }
        Write-Host "[!] источник отдал $size б (не архив) — пробую следующий"
    } catch {
        Write-Host "[!] источник недоступен: $($_.Exception.Message)"
    }
}
if (-not $ok) {
    Write-Host "[!] не удалось получить прошивку (размер $size б)"
    exit 1
}

$sha = (Get-FileHash -Algorithm SHA256 -Path $zipPath).Hash.ToLower()
# crc32 без Python (на Windows его может не быть) — считаем через C#
if (-not ("Crc32" -as [type])) {
    Add-Type -TypeDefinition @"
public static class Crc32 {
    static readonly uint[] T = new uint[256];
    static Crc32() {
        for (uint i = 0; i < 256; i++) {
            uint c = i;
            for (int k = 0; k < 8; k++) c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            T[i] = c;
        }
    }
    public static uint Compute(string path) {
        uint crc = 0xFFFFFFFFu;
        using (var fs = System.IO.File.OpenRead(path)) {
            var buf = new byte[1 << 20];
            int n;
            while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                for (int i = 0; i < n; i++) crc = T[(crc ^ buf[i]) & 0xFF] ^ (crc >> 8);
        }
        return crc ^ 0xFFFFFFFFu;
    }
}
"@
}
$crc = [Crc32]::Compute($zipPath)
Write-Host "[*] размер:    $size б, crc32 $crc"

if ($null -ne $expCrc -and "$expCrc" -ne "" -and "$expCrc" -ne "0" -and "$expCrc" -ne "$crc") {
    Write-Host "[!] crc32 не совпал (ожидался $expCrc) - файл битый"; exit 1
}
if ($expSha -and "$expSha".ToLower() -ne $sha) {
    Write-Host "[!] sha256 не совпал (ожидался $expSha) - файл битый"; exit 1
}

$dest = Join-Path $FwDir "$Version.zip"
Move-Item -Force -Path $zipPath -Destination $dest

$manifest = [ordered]@{
    platform = $Platform
    version  = $Version
    filename = "$Version.zip"
    size     = $size
    crc32    = [int64]$crc
    sha256   = $sha
    note     = $note
}
# ВАЖНО: без BOM, иначе Python-сервер не прочитает JSON (Unexpected UTF-8 BOM)
[IO.File]::WriteAllText((Join-Path $FwDir "manifest.json"),
    ($manifest | ConvertTo-Json),
    (New-Object Text.UTF8Encoding($false)))

Get-ChildItem -Path $FwDir -Filter *.zip | Where-Object { $_.Name -ne "$Version.zip" } | ForEach-Object {
    Write-Host "[*] удалён старый: $($_.Name)"
    Remove-Item $_.FullName -Force
}
Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "[OK] прошивка: $dest"
Write-Host "     manifest: $($FwDir)\manifest.json"
Write-Host 'Дальше: New-Item run\downgrade -ItemType File -Force; .\stop.ps1; .\start.ps1'
