#Requires -Version 7.0
<#
.SYNOPSIS
    Анализатор размеров файлов и папок (PowerShell 7+): дерево каталогов,
    топ файлов в консоли и итоговый ОТЧЁТ-ФАЙЛ со списком самых больших каталогов.
.DESCRIPTION
    - Размеры всех каталогов считаются за ОДИН проход по файловой системе.
    - Учёт скрытых и системных элементов (IncludeHidden в $Settings).
    - Цветовая подсветка по настраиваемым правилам (отдельно файлы/папки).
    - В конце создаётся текстовый отчёт: сводка + список самых больших каталогов.
      Размер списка (-ReportTop) и порог размера (-ReportMinSize) вынесены в параметры.
.PARAMETER Path
    Анализируемый каталог. По умолчанию берётся из $Settings.TargetPath.
.PARAMETER ReportTop
    Сколько самых больших каталогов включить в отчёт. 0 = все. По умолчанию 20.
.PARAMETER ReportMinSize
    Минимальный суммарный размер каталога для попадания в отчёт ('100MB', '1.5GB', '0').
.PARAMETER ReportPath
    Путь к файлу отчёта либо каталог, в который его сохранить.
    По умолчанию: .\DirSizeReport_yyyyMMdd_HHmmss.txt
.PARAMETER NoReport
    Не создавать файл отчёта.
.EXAMPLE
    .\Get-DirSizeReport.ps1 C:\Users\mordm\AppData -ReportTop 30 -ReportMinSize 100MB
.EXAMPLE
    .\Get-DirSizeReport.ps1 -Path D:\Data -ReportPath D:\Reports -ReportTop 0
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Path,

    [ValidateRange(0, [int]::MaxValue)]
    [int]$ReportTop = 20,

    [string]$ReportMinSize = '0',

    [string]$ReportPath,

    [switch]$NoReport
)

# Кодировка консоли (в PS7 UTF-8 по умолчанию, оставлено для надёжности)
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

#region ====================== НАСТРОЙКИ ======================

$Settings = @{
    TargetPath         = 'C:\'
    ShowTopN           = 10
    SortProperty       = 'Length'
    SortDescending     = $true
    ShowTree           = $true
    ShowFilesInTree    = $false
    ShowStatsInTree    = $true
    ShowFullPath       = $false
    DefaultColor       = 'Gray'
    FolderDefaultColor = 'Cyan'
    IncludeHidden      = $true
}

# --- Правила подсветки ФАЙЛОВ ---
$ColorRules = @(
    @{ Operator = '='; Value = 0;       Color = 'Red'      }
    @{ Operator = '>'; Value = '1GB';   Color = 'Cyan'     }
    @{ Operator = '>'; Value = '100MB'; Color = 'Magenta'  }
    @{ Operator = '>'; Value = '10MB';  Color = 'Yellow'   }
    @{ Operator = '<'; Value = '1KB';   Color = 'DarkGray' }
)

# --- Правила подсветки ПАПОК (по суммарному размеру) ---
$FolderColorRules = @(
    @{ Operator = '='; Value = 0;       Color = 'DarkGray' }
    @{ Operator = '>'; Value = '1GB';   Color = 'Red'      }
    @{ Operator = '>'; Value = '100MB'; Color = 'Magenta'  }
    @{ Operator = '>'; Value = '10MB';  Color = 'Yellow'   }
    @{ Operator = '<'; Value = '1KB';   Color = 'DarkCyan' }
)

#endregion ====================================================

#region ================== ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ ==================

function ConvertTo-Bytes {
    param($Value)
    if ($null -eq $Value) { return 0L }
    if ($Value -is [long] -or $Value -is [int] -or $Value -is [double]) { return [long]$Value }

    $s = "$Value".Trim().ToUpperInvariant()
    if ($s -match '^([0-9]+(?:[.,][0-9]+)?)\s*(TB|GB|MB|KB|B)?$') {
        $n = [double]::Parse($Matches[1].Replace(',', '.'), [System.Globalization.CultureInfo]::InvariantCulture)
        $mult = switch ($Matches[2]) {
            'TB' { 1TB } 'GB' { 1GB } 'MB' { 1MB } 'KB' { 1KB } default { 1 }
        }
        return [long]($n * $mult)
    }
    throw "Невозможно распознать размер: '$Value'"
}

function Format-FileSize {
    param([long]$Bytes)
    if ($Bytes -ge 1TB) { return '{0,8:N2} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0,8:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0,8:N2} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0,8:N2} KB' -f ($Bytes / 1KB) }
    return '{0,8}  B' -f $Bytes
}

# Единая функция подсветки: правила передаются параметром,
# пороги (Threshold) пересчитаны в байты один раз при старте.
function Get-SizeColor {
    param([long]$Size, [array]$Rules, [string]$DefaultColor)
    foreach ($rule in $Rules) {
        $hit = switch ($rule.Operator) {
            '='  { $Size -eq $rule.Threshold }
            '!=' { $Size -ne $rule.Threshold }
            '>'  { $Size -gt $rule.Threshold }
            '<'  { $Size -lt $rule.Threshold }
            '>=' { $Size -ge $rule.Threshold }
            '<=' { $Size -le $rule.Threshold }
        }
        if ($hit) { return $rule.Color }
    }
    return $DefaultColor
}

function Show-DirectoryTree {
    param(
        [System.IO.DirectoryInfo]$Dir,
        [string]$Indent = '',
        [bool]$IsLast = $true,
        [bool]$IsRoot = $true
    )

    $key = $Dir.FullName.TrimEnd('\')
    # PS7: тернарный оператор ? : вместо if/else
    $total = $dirSize.ContainsKey($key)  ? $dirSize[$key]  : 0L
    $count = $dirFiles.ContainsKey($key) ? $dirFiles[$key] : 0

    if ($IsRoot) {
        $connector = ''; $childIndent = ''
    } elseif ($IsLast) {
        $connector = '└── '; $childIndent = $Indent + '    '
    } else {
        $connector = '├── '; $childIndent = $Indent + '│   '
    }

    $folderColor = Get-SizeColor -Size $total -Rules $FolderColorRules -DefaultColor $Settings.FolderDefaultColor
    $hiddenMark  = ($Dir.Attributes -band [System.IO.FileAttributes]::Hidden) ? ' [hidden]' : ''
    $stats = $Settings.ShowStatsInTree ? "  [$count файл(ов), $(Format-FileSize $total)]" : ''

    Write-Host ($Indent + $connector) -NoNewline
    Write-Host $Dir.Name -ForegroundColor $folderColor -NoNewline
    Write-Host $hiddenMark -ForegroundColor DarkMagenta -NoNewline
    Write-Host $stats -ForegroundColor DarkGray

    # Дочерние элементы берутся из памяти — без повторных обращений к диску
    $childList  = $childrenMap.ContainsKey($key) ? $childrenMap[$key] : $null
    $childDirs  = @($childList | Where-Object { $_ -is [System.IO.DirectoryInfo] } | Sort-Object Name)
    $childFiles = $Settings.ShowFilesInTree ? @($childList | Where-Object { $_ -is [System.IO.FileInfo] } | Sort-Object Name) : @()
    $children   = $childDirs + $childFiles

    for ($i = 0; $i -lt $children.Count; $i++) {
        $last = ($i -eq $children.Count - 1)
        if ($children[$i] -is [System.IO.DirectoryInfo]) {
            Show-DirectoryTree -Dir $children[$i] -Indent $childIndent -IsLast $last -IsRoot $false
        } else {
            $f     = $children[$i]
            $c     = $last ? '└── ' : '├── '
            $color = Get-SizeColor -Size $f.Length -Rules $ColorRules -DefaultColor $Settings.DefaultColor
            $fileHiddenMark = ($f.Attributes -band [System.IO.FileAttributes]::Hidden) ? ' [hidden]' : ''

            Write-Host ($childIndent + $c) -NoNewline
            Write-Host $f.Name -ForegroundColor $color -NoNewline
            Write-Host $fileHiddenMark -ForegroundColor DarkMagenta -NoNewline
            Write-Host ("  ($(Format-FileSize $f.Length))") -ForegroundColor DarkGray
        }
    }
}

#endregion ==========================================================

#region ====================== ОСНОВНОЙ КОД ======================

$target = $Path ? $Path : $Settings.TargetPath

if (-not (Test-Path -LiteralPath $target -PathType Container)) {
    Write-Error "Каталог не найден: $target"
    return
}
$target  = (Resolve-Path -LiteralPath $target).Path
$rootKey = $target.TrimEnd('\')

# Порог для отчёта проверяем заранее, до долгого сканирования
try   { $minReportBytes = ConvertTo-Bytes $ReportMinSize }
catch { Write-Error "Некорректный -ReportMinSize: $($_.Exception.Message)"; return }

# Пороги правил подсветки конвертируем в байты один раз
foreach ($rule in ($ColorRules + $FolderColorRules)) {
    $rule.Threshold = ConvertTo-Bytes $rule.Value
}

# ---- 1. Сканирование: ОДИН проход по файловой системе ----
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$allItems = @(Get-ChildItem -LiteralPath $target -Recurse `
                -Force:$Settings.IncludeHidden -ErrorAction SilentlyContinue -ErrorVariable scanErrors)
$sw.Stop()

$allFiles = @($allItems | Where-Object { $_ -is [System.IO.FileInfo] })
$allDirs  = @($allItems | Where-Object { $_ -is [System.IO.DirectoryInfo] })

# ---- 2. Агрегация: размер каждого файла прибавляется всем его родителям ----
$dirSize     = [System.Collections.Generic.Dictionary[string, long]]::new([System.StringComparer]::OrdinalIgnoreCase)
$dirFiles    = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
$childrenMap = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::OrdinalIgnoreCase)

[void]$dirSize.TryAdd($rootKey, 0L)
[void]$dirFiles.TryAdd($rootKey, 0)

foreach ($d in $allDirs) {
    $key = $d.FullName.TrimEnd('\')
    [void]$dirSize.TryAdd($key, 0L)
    [void]$dirFiles.TryAdd($key, 0)

    if ($d.Parent) {
        $parentKey = $d.Parent.FullName.TrimEnd('\')
        if (-not $childrenMap.ContainsKey($parentKey)) {
            $childrenMap[$parentKey] = [System.Collections.Generic.List[object]]::new()
        }
        $childrenMap[$parentKey].Add($d)
    }
}

if ($Settings.ShowFilesInTree) {
    foreach ($f in $allFiles) {
        $parentKey = $f.DirectoryName.TrimEnd('\')
        if (-not $childrenMap.ContainsKey($parentKey)) {
            $childrenMap[$parentKey] = [System.Collections.Generic.List[object]]::new()
        }
        $childrenMap[$parentKey].Add($f)
    }
}

foreach ($f in $allFiles) {
    $d = $f.DirectoryName.TrimEnd('\')
    while ($d) {
        if (-not $dirSize.TryAdd($d, [long]$f.Length)) { $dirSize[$d] += $f.Length }
        if (-not $dirFiles.TryAdd($d, 1))              { $dirFiles[$d] += 1 }
        if ($d.Length -le $rootKey.Length) { break }   # дошли до корня анализа
        $d = [System.IO.Path]::GetDirectoryName($d)
        if ($d) { $d = $d.TrimEnd('\') }
    }
}

$totalCount = $allFiles.Count
$totalDirs  = $allDirs.Count
$totalSize  = $dirSize[$rootKey]

$hiddenFilesCount = @($allFiles | Where-Object { $_.Attributes -band [System.IO.FileAttributes]::Hidden }).Count
$hiddenDirsCount  = @($allDirs  | Where-Object { $_.Attributes -band [System.IO.FileAttributes]::Hidden }).Count

# ---- 3. Консольный вывод ----
$sortDir    = $Settings.SortDescending ? 'по убыв.' : 'по возр.'
$topNText   = $Settings.ShowTopN -le 0 ? 'ВСЕ' : "Топ $($Settings.ShowTopN)"
$hiddenText = $Settings.IncludeHidden ? 'ДА (скрытые + системные)' : 'НЕТ'
$repTopText = $ReportTop -le 0 ? 'ВСЕ' : "$ReportTop"
$reportInfo = $NoReport ? 'отключён (-NoReport)' : "топ $repTopText, порог $(Format-FileSize $minReportBytes)"

Write-Host "`n========================================" -ForegroundColor White
Write-Host " Анализ каталога: $target" -ForegroundColor White
Write-Host " Сортировка     : $($Settings.SortProperty) ($sortDir)" -ForegroundColor White
Write-Host " Показать файлов: $topNText" -ForegroundColor White
Write-Host " Скрытые файлы  : $hiddenText" -ForegroundColor White
Write-Host " Отчёт в файл   : $reportInfo" -ForegroundColor White
Write-Host "========================================`n" -ForegroundColor White

if ($Settings.ShowTree) {
    Write-Host '── Структура каталогов ──' -ForegroundColor Yellow
    Show-DirectoryTree -Dir (Get-Item -LiteralPath $target -Force)
    Write-Host ''
}

Write-Host '── Сводка ──' -ForegroundColor Yellow
Write-Host "Каталогов: $totalDirs (из них скрытых: $hiddenDirsCount)"
Write-Host "Файлов   : $totalCount (из них скрытых: $hiddenFilesCount)"
Write-Host "Общий размер: $(Format-FileSize $totalSize)" -ForegroundColor Green
if ($scanErrors.Count -gt 0) {
    Write-Host "Пропущено из-за ошибок доступа: $($scanErrors.Count)" -ForegroundColor DarkYellow
}
Write-Host ''

# PS7: Sort-Object -Top N — сортировка с отсечением без полного упорядочивания
if ($Settings.ShowTopN -gt 0) {
    $displayList = @($allFiles | Sort-Object -Property $Settings.SortProperty -Descending:$Settings.SortDescending -Top $Settings.ShowTopN)
} else {
    $displayList = @($allFiles | Sort-Object -Property $Settings.SortProperty -Descending:$Settings.SortDescending)
}

Write-Host '── Список файлов ──' -ForegroundColor Yellow
Write-Host ('{0}   {1}' -f (' ' * 8 + 'РАЗМЕР'), 'ПУТЬ') -ForegroundColor DarkGray
Write-Host ('{0}   {1}' -f ('-' * 14), ('-' * 60)) -ForegroundColor DarkGray

foreach ($file in $displayList) {
    $size  = Format-FileSize $file.Length
    $color = Get-SizeColor -Size $file.Length -Rules $ColorRules -DefaultColor $Settings.DefaultColor
    $displayPath = $Settings.ShowFullPath ? $file.FullName : $file.FullName.Substring($target.Length).TrimStart('\')
    $hiddenMark  = ($file.Attributes -band [System.IO.FileAttributes]::Hidden) ? ' [H]' : ''

    Write-Host "$size" -ForegroundColor $color -NoNewline
    Write-Host "   $displayPath" -ForegroundColor $color -NoNewline
    Write-Host $hiddenMark -ForegroundColor DarkMagenta
}

Write-Host "`nПоказано файлов: $($displayList.Count) из $totalCount." -ForegroundColor DarkGray

#endregion =======================================================

#region ====================== ОТЧЁТ В ФАЙЛ ======================

if (-not $NoReport) {
    Write-Host "`n── Формирование отчёта ──" -ForegroundColor Yellow

    # Рейтинг каталогов (корень анализа исключён — его размер есть в сводке)
    $dirStats = foreach ($d in $allDirs) {
        $key = $d.FullName.TrimEnd('\')
        $sz  = $dirSize.ContainsKey($key)  ? $dirSize[$key]  : 0L
        $fc  = $dirFiles.ContainsKey($key) ? $dirFiles[$key] : 0
        [pscustomobject]@{
            RelativePath = $d.FullName.Substring($target.Length).TrimStart('\')
            SizeBytes    = $sz
            FileCount    = $fc
            IsHidden     = [bool]($d.Attributes -band [System.IO.FileAttributes]::Hidden)
        }
    }

    $ranked  = @($dirStats | Where-Object { $_.SizeBytes -ge $minReportBytes } |
                 Sort-Object -Property SizeBytes -Descending)
    $topDirs = ($ReportTop -gt 0 -and $ranked.Count -gt $ReportTop) ? $ranked[0..($ReportTop - 1)] : $ranked

    # Путь отчёта: параметр, каталог из параметра или файл в текущем каталоге
    $reportFileName = 'DirSizeReport_{0:yyyyMMdd_HHmmss}.txt' -f (Get-Date)
    if (-not $ReportPath) {
        $ReportPath = Join-Path -Path (Get-Location).Path -ChildPath $reportFileName
    } elseif (Test-Path -LiteralPath $ReportPath -PathType Container) {
        $ReportPath = Join-Path -Path $ReportPath -ChildPath $reportFileName
    }

    $L = [System.Collections.Generic.List[string]]::new()
    $L.Add('================================================================')
    $L.Add(' ОТЧЁТ: САМЫЕ БОЛЬШИЕ КАТАЛОГИ')
    $L.Add((' Дата формирования : {0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date)))
    $L.Add(" Анализируемый путь: $target")
    $L.Add(" Параметры отчёта : Top=$repTopText; MinSize=$ReportMinSize; IncludeHidden=$($Settings.IncludeHidden)")
    $L.Add(' Время сканирования: ' + $sw.Elapsed.ToString('hh\:mm\:ss'))
    $L.Add(' Примечание: размер и число файлов — рекурсивно (с вложенными каталогами).')
    $L.Add('================================================================')
    $L.Add('')
    $L.Add('── Сводка ──')
    $L.Add("Каталогов   : $totalDirs (скрытых: $hiddenDirsCount)")
    $L.Add("Файлов      : $totalCount (скрытых: $hiddenFilesCount)")
    $L.Add("Общий размер: $(Format-FileSize $totalSize)")
    $L.Add("Ошибок доступа (пропущено): $($scanErrors.Count)")
    $L.Add('')
    $L.Add("── Самые большие каталоги: топ $repTopText (порог $(Format-FileSize $minReportBytes)) ──")
    $L.Add(('{0,4}  {1}  {2,9}  {3}' -f '№', ('{0,11}' -f 'РАЗМЕР'), 'ФАЙЛОВ', 'ПУТЬ'))
    $L.Add(('{0}  {1}  {2}  {3}' -f ('-' * 4), ('-' * 11), ('-' * 9), ('-' * 60)))

    $rank = 0
    foreach ($d in $topDirs) {
        $rank++
        $mark = $d.IsHidden ? ' [hidden]' : ''
        $L.Add(('{0,4}  {1}  {2,9}  {3}{4}' -f $rank, (Format-FileSize $d.SizeBytes), $d.FileCount, $d.RelativePath, $mark))
    }
    if ($topDirs.Count -eq 0) { $L.Add(' (нет каталогов, удовлетворяющих условиям)') }

    if ($scanErrors.Count -gt 0) {
        $L.Add('')
        $L.Add('── Ошибки доступа (первые 5) ──')
        foreach ($e in ($scanErrors | Select-Object -First 5)) {
            # PS7: оператор ?? (null-coalescing)
            $L.Add(' ' + ($e.TargetObject ?? $e.Exception.Message))
        }
    }

    try {
        $parent = Split-Path -Path $ReportPath -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
            New-Item -Path $parent -ItemType Directory -Force | Out-Null
        }
        Set-Content -LiteralPath $ReportPath -Value $L -Encoding utf8
        Write-Host "Отчёт сохранён: $((Resolve-Path -LiteralPath $ReportPath).Path)" -ForegroundColor Green
    } catch {
        Write-Warning "Не удалось записать отчёт '$ReportPath': $($_.Exception.Message)"
    }
}

#endregion =======================================================

Write-Host "`nГотово.`n" -ForegroundColor DarkGray
