# Vento fan guard: while Vento runs, Vento drives the fans; once it is gone,
# for whatever reason, the motherboard and the graphics card do again.
#
# Vento hands the fans back itself when it exits. This process is for the
# times it can't: a crash, a kill, a hang. A fan chip has no "BIOS default" to
# ask for - the sensor library remembers the registers it found before its
# first write, and that memory dies with Vento. So app.ps1 starts this
# process first and writes no fan speed until it has kept its own copy:
#   1. read the BIOS fan registers of every fan chip            -> Ready
#   2. wait for Vento to exit, or for its fan loop to stop beating
#   3. write the registers back, repeated until the chip took it
# The copy is also kept in fan-default.json until it was written back: if both
# processes die, the next start (same Windows session) still knows the values.
param(
    [Parameter(Mandatory = $true)][int]$VentoPid,
    [Parameter(Mandatory = $true)][string]$Tag,     # prefix of the three events app.ps1 created
    [int]$HangSeconds = 30,
    [string]$StateFile = '',   # default: fan-default.json next to this script
    [string]$LogFile = '',     # default: vento.log next to this script
    [string]$Headers = '',     # tests only: touch just these header indexes, '3 4'
    [switch]$NoGpu             # tests only
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
# not as param() defaults: $PSScriptRoot is still empty there with -File (PowerShell 5.1)
if (-not $StateFile) { $StateFile = Join-Path $root 'fan-default.json' }
if (-not $LogFile) { $LogFile = Join-Path $root 'vento.log' }
# One line into vento.log, which Vento and this process share; only Vento
# starts a new file when it gets big. Logging must never disturb the fans.
function Write-VentoLog([string]$file, [string]$who, [string]$text) {
    if (-not $file) { return }
    $line = [Text.Encoding]::UTF8.GetBytes(('{0:yyyy-MM-dd HH:mm:ss.fff}  {1,-5}  {2}' -f (Get-Date), $who, $text) + "`r`n")
    for ($i = 0; $i -lt 3; $i++) {
        try {
            $fs = New-Object IO.FileStream $file, 'Append', 'Write', 'ReadWrite, Delete'
            try { $fs.Write($line, 0, $line.Length) } finally { $fs.Dispose() }
            return
        } catch { Start-Sleep -Milliseconds 10 }
    }
}
function Write-GuardLog([string]$m) { Write-VentoLog $LogFile 'guard' $m }

$only = @($Headers -split '\D+' | Where-Object { $_ } | ForEach-Object { [int]$_ })

$anyInst = [Reflection.BindingFlags]'Instance,Public,NonPublic'
$anyStat = [Reflection.BindingFlags]'Static,Public,NonPublic'

# The sensor library, loaded from lib\ like app.ps1 does. The installer waits
# for this process (Global\VentoGuard) before it replaces the files.
function Import-Libs {
    foreach ($dll in Get-ChildItem (Join-Path $root 'lib') -Filter *.dll) {
        try { [void][Reflection.Assembly]::LoadFrom($dll.FullName) } catch { }
    }
    $script:lhm = [LibreHardwareMonitor.Hardware.Computer].Assembly
}

# --- fan chips: the library's own save and restore, one chip object each ---
# Where the library's restore is not enough, X keeps what is missing:
#   NCT6683/6686/6687: it never clears the "manual" bit of a header it found on
#     automatic, and keeps one of the seven curve points it overwrites (6687DR)
#   W836xx: it keeps the mode, not the duty
#   IT87xx with Gigabyte's extra fan controller: "was it on" is known only to
#     the process that switched it off
function Get-Chips($pc) {
    $out = @()
    foreach ($hw in $pc.Hardware) {
        foreach ($sub in $hw.SubHardware) {
            $f = $sub.GetType().GetField('_superIO', $anyInst)
            if (-not $f) { continue }
            $io = $f.GetValue($sub); $t = $io.GetType(); $have = @($io.Controls).Count
            if ($have -eq 0) { continue }
            $save = $t.GetMethods($anyInst) | Where-Object { $_.Name -like 'SaveDefaultFan*' -and $_.GetParameters().Count -eq 1 } | Select-Object -First 1
            $need = $t.GetFields($anyInst) | Where-Object { $_.Name -match '^_restoreDefault.*Required$' } | Select-Object -First 1
            if (-not $save -or -not $need) { $script:open += [string]$t.Name; continue }
            $n = [math]::Min($have, $need.GetValue($io).Length)
            if ($n -lt $have) { $script:open += [string]$io.Chip }
            $idx = @(0..([math]::Max(0, $n - 1)) | Where-Object { $_ -lt $n -and ($only.Count -eq 0 -or $only -contains $_) })
            $giga = $null; $gf = $t.GetField('_gigabyteController', $anyInst); if ($gf) { $giga = $gf.GetValue($io) }
            $out += @{ Io = $io; Name = [string]$io.Chip; Save = $save; Need = $need; Idx = $idx; Saved = @(); X = @{}; Giga = $giga
                       Msi = ([string]$io.Chip -match '^NCT668[367]'); W836 = ($t.Name -eq 'W836XX')
                       Init = @($t.GetFields($anyInst) | Where-Object { $_.Name -like '_initial*' -and $_.FieldType.IsArray }) }
        }
    }
    return , $out
}
function Get-Priv($o, [string]$name) { return $o.GetType().GetField($name, $anyInst).GetValue($o) }
function Read-Reg($c, [int]$a) {
    if ($c.W836) { return [int]$c.Io.GetType().GetMethod('ReadByte', $anyInst, $null, [type[]]@([byte], [byte]), $null).Invoke($c.Io, @([byte]0, [byte]$a)) }
    return [int]$c.Io.GetType().GetMethod('ReadByte', $anyInst, $null, [type[]]@([uint16]), $null).Invoke($c.Io, @([uint16]$a))
}
function Write-Reg($c, [int]$a, [int]$v) {
    if ($c.W836) { [void]$c.Io.GetType().GetMethod('WriteByte', $anyInst, $null, [type[]]@([byte], [byte], [byte]), $null).Invoke($c.Io, @([byte]0, [byte]$a, [byte]$v)); return }
    [void]$c.Io.GetType().GetMethod('WriteByte', $anyInst, $null, [type[]]@([uint16], [byte]), $null).Invoke($c.Io, @([uint16]$a, [byte]$v))
}
# the duty registers of an MSI header: seven curve points or a single one
function Get-MsiRegs($c, [int]$i) {
    $r = [int](Get-Priv $c.Io 'FAN_PWM_COMMAND_REG')[$i]
    if ($r -eq 0xFFF) { return , @() }         # the library's "unknown"
    if ($c.Name -eq 'NCT6687DR' -and $i -gt 8) { return , @(0..6 | ForEach-Object { $r + 2 * $_ }) }
    return , @($r)
}
function Save-Extra($c) {
    $c.X = @{}
    foreach ($i in $c.Saved) {
        if ($c.Msi) {
            $c.X["m$i"] = (Read-Reg $c ([int](Get-Priv $c.Io 'FAN_CONTROL_MODE_REG')[$i])) -band ((1 -shl $i) -band 0xFF)
            foreach ($r in (Get-MsiRegs $c $i)) { $c.X["r$r"] = Read-Reg $c $r }
        } elseif ($c.W836) { $r = [int](Get-Priv $c.Io '_fanPwmRegister')[$i]; $c.X["r$r"] = Read-Reg $c $r }
    }
    if ($c.Giga) {
        # Enable() reads the state before it changes anything; Restore() undoes the change
        if ($c.Giga.Enable($true)) {
            foreach ($n in '_initialState', '_restoreEnabled') { $f = $c.Giga.GetType().GetField($n, $anyInst); if ($f) { $c.X['giga'] = [int][bool]$f.GetValue($c.Giga) } }
            $c.Giga.Restore()
        }
    }
}
function Restore-Msi($c, [int]$i) {
    $mr = [int](Get-Priv $c.Io 'FAN_CONTROL_MODE_REG')[$i]; $rr = [int](Get-Priv $c.Io 'FAN_PWM_REQUEST_REG')[$i]
    $bit = (1 -shl $i) -band 0xFF
    Write-Reg $c $mr (((Read-Reg $c $mr) -band (0xFF -bxor $bit)) -bor [int]$c.X["m$i"])
    Write-Reg $c $rr 0x80; Start-Sleep -Milliseconds 50
    foreach ($r in (Get-MsiRegs $c $i)) { if ($c.X.ContainsKey("r$r")) { Write-Reg $c $r ([int]$c.X["r$r"]) } }
    Write-Reg $c $rr 0x40; Start-Sleep -Milliseconds 50
    $c.Need.GetValue($c.Io)[$i] = $false
}
function Restore-Giga($c) {
    if (-not $c.Giga -or -not $c.X.ContainsKey('giga')) { return }
    $t = $c.Giga.GetType()
    foreach ($n in '_current', '_enabled') { $f = $t.GetField($n, $anyInst); if ($f) { $f.SetValue($c.Giga, $null) } }   # read again, Vento changed it
    foreach ($n in '_initialState', '_restoreEnabled') { $f = $t.GetField($n, $anyInst); if ($f) { $f.SetValue($c.Giga, [bool]$c.X['giga']) } }
    Invoke-Bus { $c.Giga.Restore() }
}
function Invoke-Bus([scriptblock]$do) {
    $mx = $script:lhm.GetTypes() | Where-Object { $_.Name -eq 'Mutexes' } | Select-Object -First 1
    # own names here: $do sees the variables of this function, not its caller's
    for ($busTry = 0; $busTry -lt 50; $busTry++) {
        if ($mx.GetMethod('WaitIsaBus', $anyStat).Invoke($null, @(100))) {
            try { & $do } finally { [void]$mx.GetMethod('ReleaseIsaBus', $anyStat).Invoke($null, @()) }
            return
        }
    }
    throw 'fan chip stayed busy'
}
function Save-Chips($chips) {
    foreach ($c in $chips) {
        Invoke-Bus {
            foreach ($i in $c.Idx) { [void]$c.Save.Invoke($c.Io, @([int]$i)) }
            $c.Saved = @($c.Idx | Where-Object { $c.Need.GetValue($c.Io)[$_] })
            Save-Extra $c
        }
        if ($c.Saved.Count -lt $c.Idx.Count) { $script:open += $c.Name }
    }
}
# After a hang the kept values stay the truth: the chip is not read again, it
# may already hold speeds of a Vento that woke up.
function Set-Armed($chips) { foreach ($c in $chips) { foreach ($i in $c.Saved) { $c.Need.GetValue($c.Io)[$i] = $true } } }
# SetControl(index, null) writes the kept registers back and clears the
# header's flag. It does nothing at all while another program holds the bus,
# hence the flag check and the repeats.
function Restore-Chips($chips) {
    $left = 0
    foreach ($c in $chips) {
        foreach ($i in $c.Idx) {
            for ($n = 0; $n -lt 40 -and $c.Need.GetValue($c.Io)[$i]; $n++) {
                try {
                    if ($c.Msi -and $c.X.ContainsKey("m$i")) { Invoke-Bus { Restore-Msi $c $i } }
                    else {
                        if ($c.W836) { $r = [int](Get-Priv $c.Io '_fanPwmRegister')[$i]; if ($c.X.ContainsKey("r$r")) { Invoke-Bus { Write-Reg $c $r ([int]$c.X["r$r"]) } } }
                        $c.Io.SetControl([int]$i, $null)
                    }
                } catch { }
                if ($c.Need.GetValue($c.Io)[$i]) { Start-Sleep -Milliseconds 50 }
            }
            if ($c.Need.GetValue($c.Io)[$i]) { $left++ }
        }
        Restore-Giga $c
    }
    return $left
}

# --- the copy on disk ---
function Get-BootTime { return (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime() }
function Export-State($chips) {
    $o = @{ boot = (Get-BootTime).ToString('o'); chips = @(foreach ($c in $chips) {
        $f = @{}; foreach ($x in $c.Init) { $f[$x.Name] = @($x.GetValue($c.Io) | ForEach-Object { [int]$_ }) }
        @{ name = $c.Name; fields = $f; extra = $c.X }
    }) }
    $o | ConvertTo-Json -Depth 6 | Out-File $StateFile -Encoding utf8
}
# A file left behind means nobody restored the fans: put its values back
# before anything is read from the chips. Only for the running Windows
# session - after a restart the BIOS has set the chips up again.
function Import-State($chips) {
    if (-not (Test-Path $StateFile)) { return }
    try {
        $o = Get-Content $StateFile -Raw | ConvertFrom-Json
        $boot = [DateTime]::Parse([string]$o.boot, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        if ([math]::Abs(((Get-BootTime) - $boot).TotalSeconds) -gt 60) { return }
        $saved = @($o.chips)
        if ($saved.Count -ne $chips.Count) { return }
        for ($k = 0; $k -lt $chips.Count; $k++) {
            $c = $chips[$k]
            if ([string]$saved[$k].name -ne $c.Name) { return }
            foreach ($x in $c.Init) {
                $src = @($saved[$k].fields.($x.Name)); $dst = $x.GetValue($c.Io)
                if ($src.Count -ne $dst.Length) { return }
                for ($i = 0; $i -lt $dst.Length; $i++) { $dst.SetValue([Convert]::ChangeType($src[$i], $dst.GetType().GetElementType()), $i) }
            }
            $c.X = @{}
            if ($saved[$k].extra) { foreach ($p in $saved[$k].extra.PSObject.Properties) { $c.X[$p.Name] = [int]$p.Value } }
            foreach ($i in $c.Idx) { $c.Need.GetValue($c.Io)[$i] = $true }
        }
        [void](Restore-Chips $chips)
        Write-GuardLog 'the last run ended without handing the fans back; done now'
    } catch { Write-GuardLog "old fan values not usable: $($_.Exception.Message)" }
}

# --- graphics card: its driver knows the default, nothing to keep ---
function Restore-Gpu {
    if ($NoGpu) { return }
    $amd = $false
    try { $amd = [bool](Get-Content (Join-Path $root 'settings.json') -Raw | ConvertFrom-Json).amdFanControl } catch { }
    $g = New-Object LibreHardwareMonitor.Hardware.Computer
    $g.IsGpuEnabled = $true
    $g.Open()
    # no $g.Close(): it also closes the bus lock the fan chips still need
    foreach ($hw in $g.Hardware) {
        $type = [string]$hw.HardwareType
        if ($type -ne 'GpuNvidia' -and -not ($type -eq 'GpuAmd' -and $amd)) { continue }
        foreach ($s in $hw.Sensors) { if ($s.Control) { $s.Control.SetDefault() } }
    }
}
function Restore-All($chips, $between = $null) {
    # chips and card on their own: a failure of one must not stop the other
    $ok = $true
    try { $left = Restore-Chips $chips; if ($left) { $ok = $false; Write-GuardLog "$left fan header(s) did not take their BIOS setting back" } } catch { $ok = $false; Write-GuardLog "motherboard: $($_.Exception.Message)" }
    if ($between) { [void]$between.Set() }
    try { Restore-Gpu } catch { $ok = $false; Write-GuardLog "graphics card: $($_.Exception.Message)" }
    return $ok
}

$pc = $null; $script:open = @(); $mine = $null; $held = $false
try {
    $vento = [Diagnostics.Process]::GetProcessById($VentoPid)
    [void]$vento.Handle      # keeps the id from being reused
    $evReady = [Threading.EventWaitHandle]::OpenExisting("$Tag-ready")
    $evBeat  = [Threading.EventWaitHandle]::OpenExisting("$Tag-beat")
    $evLost  = [Threading.EventWaitHandle]::OpenExisting("$Tag-lost")
    # One guard at a time: the one of a Vento that just ended first finishes.
    # The uninstaller waits for this lock too.
    $mine = New-Object Threading.Mutex $false, 'Global\VentoGuard'
    try { $held = $mine.WaitOne(12000) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (-not $held) { throw 'the guard of the last run is still busy' }
    Import-Libs
    $pc = New-Object LibreHardwareMonitor.Hardware.Computer
    $pc.IsMotherboardEnabled = $true
    $pc.Open()
    $chips = Get-Chips $pc
    Import-State $chips
    Save-Chips $chips
    # only the second safety net: a folder that can't be written must not end the guard
    try { Export-State $chips } catch { Write-GuardLog "no copy on disk: $($_.Exception.Message)" }
    Write-GuardLog ('BIOS fan settings kept: ' + $(if ($chips.Count) { @($chips | ForEach-Object { '{0}, {1} headers' -f $_.Name, $_.Idx.Count }) -join '; ' } else { 'no fan chip found' }))
    if ($script:open.Count) {
        Write-GuardLog "can't give everything back on: $(@($script:open | Select-Object -Unique) -join ', '); Zero RPM stays off"
        try { [void][Threading.EventWaitHandle]::OpenExisting("$Tag-partial").Set() } catch { }
    }
    [void]$evReady.Set()
    # from here on it only waits: give the memory of the start back
    [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()
    try { $me = [Diagnostics.Process]::GetCurrentProcess(); $me.MaxWorkingSet = $me.MaxWorkingSet } catch { }

    # One missed beat per second waited, not elapsed time: a PC that slept
    # adds one miss, not hours.
    $missed = 0; $beating = $false; $given = $false
    while (-not $vento.HasExited) {
        if ($evBeat.WaitOne(1000)) { $missed = 0; $beating = $true; $given = $false; Start-Sleep -Milliseconds 500; continue }
        if (-not $beating -or $given) { continue }
        $missed++
        if ($missed -lt $HangSeconds) { continue }
        Write-GuardLog "Vento's fan loop has not answered for $HangSeconds s; fans handed back"
        # Vento sees Lost if it wakes up again and starts over from the BIOS
        # state. Set after the chips and again after the card: whatever it
        # wrote while this was still restoring is then written once more.
        [void](Restore-All $chips $evLost)
        [void]$evLost.Set()
        Set-Armed $chips
        $given = $true
    }
    $code = $null; try { $code = $vento.ExitCode } catch { }
    Write-GuardLog "Vento has ended (exit code $code), giving the fans back"
    if (Restore-All $chips) {
        Write-GuardLog 'motherboard and graphics card are in charge again'
        Remove-Item $StateFile -Force -ErrorAction SilentlyContinue }
} catch {
    Write-GuardLog ($_ | Out-String).Trim()
} finally {
    # Close() would only repeat the restore: every flag is already cleared
    if ($pc) { try { $pc.Close() } catch { } }
    if ($held) { try { $mine.ReleaseMutex() } catch { } }
}
