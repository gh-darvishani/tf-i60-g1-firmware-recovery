@echo off
setlocal DisableDelayedExpansion
set "MODEM_BATCH=%~f0"
powershell.exe -NoLogo -NoProfile -Command "$ErrorActionPreference='Stop'; try { $s=Get-Content -LiteralPath $env:MODEM_BATCH -Raw; $p=$s.IndexOf(('###'+'POWERSHELL###')); if($p -lt 0){throw 'PowerShell marker missing.'}; $code=$s.Substring($p+16); $tokens=$null; $errors=$null; $null=[System.Management.Automation.Language.Parser]::ParseInput($code,[ref]$tokens,[ref]$errors); if($errors.Count -gt 0){foreach($e in $errors){Write-Host ('Parse error at line '+$e.Extent.StartLineNumber+': '+$e.Message) -ForegroundColor Red}; exit 1}; & ([scriptblock]::Create($code)) } catch { Write-Host ('ERROR: '+$_.Exception.Message) -ForegroundColor Red; exit 1 }"
set "RESULT=%ERRORLEVEL%"
echo.
echo Exit code: %RESULT%
echo Installation log folder: logs\install beside this BAT
if not "%RESULT%"=="0" echo Installation stopped or not confirmed. Review the log.
pause
exit /b %RESULT%
###POWERSHELL###
$ErrorActionPreference = 'Stop'
# Installer for the user's own TF-i60 G1 only.
# Source: existing G1 files, NOT the PLDT PRG packages.
# Explicit local configuration is required. Do not guess the MAC from the network.
$RepoDir=Split-Path -Parent $env:MODEM_BATCH
$ConfigPath=Join-Path $RepoDir 'config.json'
if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {throw 'Copy config.example.json to config.json and enter the actual isolated target modem and Ethernet adapter values.'}
$cfg=Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
function Get-ConfigIPv4([string]$Value,[string]$Name) {
    if ($Value -notmatch '^([0-9]{1,3}\.){3}[0-9]{1,3}$') {throw "Set $Name to a valid explicit IPv4 address in config.json."}
    $ip=[Net.IPAddress]::Parse($Value)
    if ($ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $ip.ToString() -cne $Value) {throw "Set $Name to a canonical IPv4 address."}
    return $Value
}
$Modem=Get-ConfigIPv4 ([string]$cfg.modem_ip) 'modem_ip'
$SourceIP=Get-ConfigIPv4 ([string]$cfg.source_ip) 'source_ip'
if ($Modem -eq $SourceIP) {throw 'Modem and local adapter IPv4 must differ.'}
$ExpectedMac=([string]$cfg.expected_mac).Replace('-',':').ToUpperInvariant()
if ($ExpectedMac -notmatch '^([0-9A-F]{2}:){5}[0-9A-F]{2}$' -or $ExpectedMac -eq '00:00:00:00:00:00' -or $ExpectedMac -eq 'FF:FF:FF:FF:FF:FF') {throw 'Set expected_mac to the verified LAN MAC of your own target device.'}
$Port=23
$script:LanIfIndex=$null
$FirmwareDir=[string]$cfg.firmware_dir
if ([string]::IsNullOrWhiteSpace($FirmwareDir)) {throw 'Set firmware_dir in config.json.'}
if (-not [IO.Path]::IsPathRooted($FirmwareDir)) {$FirmwareDir=Join-Path $RepoDir $FirmwareDir}
$RunDir = Join-Path (Join-Path $RepoDir 'logs\install') (Get-Date -Format 'yyyyMMdd-HHmmss')
$null = New-Item -ItemType Directory -Path $RunDir -Force
$Log = Join-Path $RunDir 'G1_Telnet_Install.log'
$script:Client = $null
$script:Stream = $null
$script:TelnetState = 0
$script:TelnetVerb = 0
$script:Wrote = $false
$script:LastWrite = 'none'
$script:Attached = $false # True only for a UBI attachment made by this run.
$script:Bank1Ubi = $null
$script:CreatedUbiNode = $null
$script:Staged = $false
$script:GeneratedFile = $null
$script:RemoteTemp = $null
$script:KeepRemoteTemp = $false
$script:RootStreamOpen = $false
$script:RootPipe = $null
$script:RootStreamLog = $null
$script:AckRecordWidth = 768
$KernelHash='c6d4f3a26666db2b422d0fa87060730a32a35fecdfda1c281bb4126ca3d1ab0f'
$OldRootHash='b4a1bf8821d2807536adfdf439418ccde00dfc76ca14db7c2753613583da6d98'
$NewRootHash='22a16bf94b75681e0091154e142c09925cb0aac1465aa4fb216da4cd39998831'
$TkHash='807fc4eb0f3b8111654baf9cec5a76167d6654b8972dad94e3e674ee74cb52b5'
$LogicalHash='31f8e580423c21d1b7ffcb683197787f5510e03fa7fac9e31001069fda01cf14'
$Sources=@(
    @{Name='mtd9'; Size=4194304; Hash=$KernelHash},
    @{Name='mtd11'; Size=31457280; Hash=$NewRootHash},
    @{Name='mtd13'; Size=5242880; Hash=$TkHash}
)
$Targets=@(
    @{Name='mtd8'; Size=4194304; Source='mtd9'; Hash=$KernelHash},
    @{Name='mtd10'; Size=31457280; Source='mtd11'; Hash=$NewRootHash},
    @{Name='mtd12'; Size=5242880; Source='mtd13'; Hash=$TkHash}
)
function Log([string]$Message) {
    $line = "$(Get-Date -Format 'HH:mm:ss') $Message"
    Add-Content -LiteralPath $Log -Value $line -Encoding UTF8
    Write-Host $line
}
# Resolve the target hardware only on the adapter holding the configured Ethernet source IP.
# This intentionally does not disable Wi-Fi or change network settings.
function Init-TargetLock {
    $adapters = @(Get-NetIPAddress -IPAddress $SourceIP -AddressFamily IPv4 -ErrorAction Stop)
    if ($adapters.Count -ne 1) {throw "Expected exactly one adapter with source IP $SourceIP."}
    $script:LanIfIndex = [int]$adapters[0].InterfaceIndex
    Log "Target lock: IP=$Modem, MAC=$ExpectedMac, source=$SourceIP, interface=$($adapters[0].InterfaceAlias)"
    if (-not ('Chalak.ModemArp' -as [type])) {
        Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
namespace Chalak {
    public static class ModemArp {
        [DllImport("iphlpapi.dll", ExactSpelling=true)]
        public static extern uint SendARP(uint destination, uint source, [Out] byte[] address, ref uint length);
    }
}
'@
    }
}
function Assert-TargetMac([bool]$Refresh=$false) {
    $adapter=@(Get-NetIPAddress -IPAddress $SourceIP -AddressFamily IPv4 -ErrorAction Stop)
    if ($adapter.Count -ne 1 -or [int]$adapter[0].InterfaceIndex -ne $script:LanIfIndex) {throw 'The original Windows network adapter is no longer available.'}
    if ($Refresh) {
        # Clear only the dynamic neighbor entry for this exact IP and interface.
        $old=Get-NetNeighbor -InterfaceIndex $script:LanIfIndex -IPAddress $Modem -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($null -ne $old -and $old.State -ne 'Permanent') {
            $old | Remove-NetNeighbor -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
    $dest=[BitConverter]::ToUInt32([Net.IPAddress]::Parse($Modem).GetAddressBytes(),0)
    $source=[BitConverter]::ToUInt32([Net.IPAddress]::Parse($SourceIP).GetAddressBytes(),0)
    $bytes=New-Object byte[] 32
    [uint32]$length=$bytes.Length
    $result=[Chalak.ModemArp]::SendARP($dest,$source,$bytes,[ref]$length)
    if ($result -ne 0 -or $length -ne 6) {throw "The expected device is not reachable on the selected adapter (ARP=$result)."}
    $seen=($bytes[0..5] | ForEach-Object {$_.ToString('X2')}) -join ':'
    if ($seen -ine $ExpectedMac) {throw "WRONG MODEM at $Modem. Expected $ExpectedMac; found $seen. Do not send commands to this device."}
}
function Assert-RemoteMac {
    # Verify a matching interface MAC from the already authorized maintenance shell.
    $actual=Shell-OK 'cat /sys/class/net/*/address' 10
    $pattern='(?im)^\s*'+[regex]::Escape($ExpectedMac)+'\s*$'
    if ($actual -notmatch $pattern) {throw "Shell does not report the expected MAC $ExpectedMac. No flash or rollback will be issued."}
}
function Close-Shell {
    if ($null -ne $script:Stream) {try {$script:Stream.Dispose()} catch {}}
    if ($null -ne $script:Client) {try {$script:Client.Close()} catch {}}
    $script:Stream = $null
    $script:Client = $null
    $script:TelnetState = 0
}
function Connect-Shell {
    Close-Shell
    Assert-TargetMac $true
    $script:Client = New-Object System.Net.Sockets.TcpClient
    $script:Client.NoDelay = $true
    $script:Client.Client.Bind([Net.IPEndPoint]::new([Net.IPAddress]::Parse($SourceIP),0))
    $ar = $script:Client.BeginConnect($Modem,$Port,$null,$null)
    try {
        if (-not $ar.AsyncWaitHandle.WaitOne(4000)) {throw 'Maintenance shell connection timed out.'}
        $script:Client.EndConnect($ar)
    } finally {$ar.AsyncWaitHandle.Close()}
    $script:Stream = $script:Client.GetStream()
    $script:Stream.WriteTimeout = 5000
    Assert-TargetMac
}
function Send-Text([string]$Value) {
    $b = [Text.Encoding]::ASCII.GetBytes($Value + "`r`n")
    $script:Stream.Write($b,0,$b.Length)
    $script:Stream.Flush()
}
# Telnet control bytes are negotiated defensively; no credentials or service-enabling requests.
function Convert-Packet([byte[]]$Buffer,[int]$Count) {
    if ($script:TelnetState -eq 0 -and [Array]::IndexOf($Buffer,[byte]255,0,$Count) -lt 0) {
        return [Text.Encoding]::ASCII.GetString($Buffer,0,$Count)
    }
    $sb = New-Object Text.StringBuilder
    for ($i=0;$i -lt $Count;$i++) {
        $v=[int]$Buffer[$i]
        switch ($script:TelnetState) {
            0 {if ($v -eq 255) {$script:TelnetState=1} else {$null=$sb.Append([char]$v)} }
            1 {
                if ($v -eq 255) {$null=$sb.Append([char]255);$script:TelnetState=0}
                elseif ($v -ge 251 -and $v -le 254) {$script:TelnetVerb=$v;$script:TelnetState=2}
                elseif ($v -eq 250) {$script:TelnetState=3}
                else {$script:TelnetState=0}
            }
            2 {
                if ($script:TelnetVerb -eq 251 -or $script:TelnetVerb -eq 253) {
                    $reply=if ($script:TelnetVerb -eq 251) {254} else {252}
                    $r=[byte[]]@(255,$reply,$v)
                    $script:Stream.Write($r,0,$r.Length)
                }
                $script:TelnetState=0
            }
            3 {if ($v -eq 255) {$script:TelnetState=4}}
            4 {if ($v -eq 240) {$script:TelnetState=0} else {$script:TelnetState=3}}
        }
    }
    return $sb.ToString()
}
function Invoke-Shell([string]$Command,[int]$TimeoutSeconds=30,[int]$MaxChars=1000000) {
    if ($null -eq $script:Stream) {throw 'Maintenance shell is not connected.'}
    $id=[Guid]::NewGuid().ToString('N')
    $begin='__CH_BEGIN_'+$id+'__'
    $end='__CH_END_'+$id+'__'
    if ($Command.Contains("`n")) {
        # Keep each line below the terminal's canonical input limit. Preserve
        # the here-document delimiter on a line of its own.
        $wire=('printf ''\n{0}\n''; {{' -f $begin) + "`n" + $Command + "`n" + ('}}; _chalak_rc=$?; printf ''\n{0}:%s\n'' "$_chalak_rc"' -f $end)
        # Do not burst a full batch into the small router PTY. Give the
        # interactive shell time to consume each bounded input line.
        foreach ($line in ($wire -split '\r?\n')) {
            Send-Text $line
            [Threading.Thread]::Sleep(8)
        }
    } else {
        $wire=('printf ''\n{0}\n''; {{ {1}; }}; _chalak_rc=$?; printf ''\n{2}:%s\n'' "$_chalak_rc"' -f $begin,$Command,$end)
        Send-Text $wire
    }
    $sw=[Diagnostics.Stopwatch]::StartNew()
    $buf=New-Object byte[] 16384
    $out=New-Object Text.StringBuilder
    $tail=''
    $endPattern='(?m)^'+[regex]::Escape($end)+':([0-9]+)\r?$'
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        if (-not $script:Stream.DataAvailable) {
            if ($script:Client.Client.Poll(0,[System.Net.Sockets.SelectMode]::SelectRead) -and $script:Client.Client.Available -eq 0) {throw 'Maintenance shell disconnected.'}
            Start-Sleep -Milliseconds 50
            continue
        }
        $n=$script:Stream.Read($buf,0,$buf.Length)
        if ($n -le 0) {throw 'Maintenance shell disconnected.'}
        $chunk=Convert-Packet $buf $n
        $null=$out.Append($chunk)
        if ($out.Length -gt $MaxChars) {throw 'Unexpectedly large shell output.'}
        $scan=$tail+$chunk
        $m=[regex]::Match($scan,$endPattern)
        if ($m.Success -and ($scan.Length -gt ($m.Index+$m.Length) -or $scan.EndsWith("`n"))) {
            $raw=$out.ToString()
            $startMatch=[regex]::Match($raw,('(?m)^'+[regex]::Escape($begin)+'\r?\n'))
            if (-not $startMatch.Success) {throw 'Unexpected shell response framing.'}
            $finish=[regex]::Match($raw,$endPattern)
            if (-not $finish.Success -or $finish.Index -lt ($startMatch.Index+$startMatch.Length)) {throw 'Unexpected shell response framing.'}
            $body=$raw.Substring($startMatch.Index+$startMatch.Length,$finish.Index-$startMatch.Index-$startMatch.Length).Trim()
            return @{Code=[int]$finish.Groups[1].Value;Output=$body}
        }
        $tail=$scan.Substring([Math]::Max(0,$scan.Length-512))
    }
    throw "Shell command timed out after $TimeoutSeconds seconds."
}
function Shell-OK([string]$Command,[int]$Seconds=30,[int]$MaxChars=1000000) {
    $r=Invoke-Shell $Command $Seconds $MaxChars
    if ($r.Code -ne 0) {throw "Shell error ($($r.Code)): $($r.Output.Substring(0,[Math]::Min(300,$r.Output.Length)))"}
    return $r.Output
}
function Wait-Shell([int]$Seconds) {
    $sw=[Diagnostics.Stopwatch]::StartNew()
    $lastError=''
    while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
        try {
            Connect-Shell
            $hello=Shell-OK 'id -u' 5
            if ($hello -notmatch '(?m)^\s*0\s*$') {throw 'A maintenance shell with authorized root access was not confirmed.'}
            Assert-RemoteMac
            Assert-TargetMac
            Log "Verified same modem: $ExpectedMac"
            return
        } catch {
            $reason=$_.Exception.Message
            if ($reason -ne $lastError) {Log "Waiting for correct modem: $reason";$lastError=$reason}
            Close-Shell
        }
        Start-Sleep -Seconds 3
    }
    throw "The correct modem or its authorized maintenance shell is unavailable. Last check: $lastError"
}
function Get-Bank {
    Assert-TargetMac
    Assert-RemoteMac
    $c=Shell-OK 'cat /proc/cmdline'
    if ($c -notmatch '(?:^|\s)root=ubi0:rootfs(?:\s|$)') {throw 'Unexpected root filesystem.'}
    if ($c -match '(?:^|\s)ubi\.mtd=10,2048(?:\s|$)' -and $c -match '(?:^|\s)active=linux,rootfs,(?:tk|unknown)(?:\s|$)') {return 1}
    if ($c -match '(?:^|\s)ubi\.mtd=11,2048(?:\s|$)' -and $c -match '(?:^|\s)active=linux2,rootfs2,tk2(?:\s|$)') {return 2}
    throw 'Unrecognized bank. No active partitions will be erased.'
}
function Verify-Layout {
    $layout=Shell-OK 'cat /proc/mtd'
    $expected=@(
        @{Name='mtd8';Hex='00400000';Label='linux'},
        @{Name='mtd9';Hex='00400000';Label='linux2'},
        @{Name='mtd10';Hex='01e00000';Label='rootfs'},
        @{Name='mtd11';Hex='01e00000';Label='rootfs2'},
        @{Name='mtd12';Hex='00500000';Label='tk'},
        @{Name='mtd13';Hex='00500000';Label='tk2'}
    )
    foreach ($item in $expected) {
        $pattern='(?m)^\s*'+[regex]::Escape($item.Name)+':\s+'+$item.Hex+'\s+00020000\s+"'+[regex]::Escape($item.Label)+'"\s*$'
        if ($layout -notmatch $pattern) {throw "Unexpected MTD layout: $($item.Name)"}
    }
    Log 'MTD layout verified.'
}
function Get-RemoteHash([string]$Path) {
    $s=Shell-OK ("sha256sum "+$Path) 180
    $match=[regex]::Match($s,'(?im)^\s*([0-9a-f]{64})\s+')
    if (-not $match.Success) {throw "No SHA256 returned for $Path"}
    return $match.Groups[1].Value.ToLowerInvariant()
}
function Assert-InactiveBank1 {
    if ((Get-Bank) -ne 2) {throw 'Expected active bank 2; no bank-1 write will be performed.'}
    Verify-Layout
}
function Get-UBIInventory {
    # Query the kernel mapping, not a guessed UBI device number.
    $raw=Shell-OK 'for f in /sys/class/ubi/ubi[0-9]*/mtd_num; do [ -r "$f" ] || continue; d=${f%/mtd_num}; printf "%s %s\n" "${d##*/}" "$(cat "$f")"; done'
    $map=@{}
    foreach($line in ($raw -split '[\r\n]+')) {
        if ($line -match '^\s*ubi([0-9]+)\s+([0-9]+)\s*$') {
            $id=[int]$Matches[1];$mtd=[int]$Matches[2]
            if ($map.ContainsKey($id)) {throw 'Ambiguous UBI device inventory.'}
            $map[$id]=$mtd
        }
    }
    # The current firmware mounts mtd11 as ubi0:rootfs.
    if (-not $map.ContainsKey(0) -or $map[0] -ne 11) {throw 'UBI inventory does not confirm the active rootfs on mtd11 (ubi0).'}
    return $map
}
function Select-Bank1Ubi {
    Assert-InactiveBank1
    $map=Get-UBIInventory
    foreach($id in ($map.Keys | Sort-Object)) {Log "Detected UBI: ubi$id -> mtd$($map[$id])"}
    $existing=@($map.Keys | Where-Object {$map[$_] -eq 10})
    if ($existing.Count -gt 1) {throw 'Ambiguous UBI mapping for bank-1 mtd10.'}
    if ($existing.Count -eq 1) {
        $script:Bank1Ubi=[int]$existing[0]
        if ($script:Bank1Ubi -eq 0) {throw 'Refusing to use active UBI device.'}
        Log "Reusing existing inactive mtd10 attachment: ubi$script:Bank1Ubi"
    } else {
        $free=@(1..31 | Where-Object {-not $map.ContainsKey([int]$_)})
        if ($free.Count -eq 0) {throw 'No free UBI device number.'}
        $script:Bank1Ubi=[int]$free[0]
        Log "Attaching inactive mtd10 to free ubi$script:Bank1Ubi"
        # The kernel rejects an occupied index or a second attachment to the same MTD.
        $null=Shell-OK ("ubiattach /dev/ubi_ctrl -m 10 -d "+$script:Bank1Ubi+" -O 2048") 120
        $script:Attached=$true
    }
    Assert-Bank1Volume
}
function Assert-Bank1Volume {
    Assert-InactiveBank1
    if ($null -eq $script:Bank1Ubi -or $script:Bank1Ubi -lt 1 -or $script:Bank1Ubi -gt 31) {throw 'Inactive UBI device was not selected.'}
    $name='ubi'+$script:Bank1Ubi
    $vol=$name+'_0'
    $base='/sys/class/ubi/'
    $map=Get-UBIInventory
    if (-not $map.ContainsKey($script:Bank1Ubi) -or $map[$script:Bank1Ubi] -ne 10) {throw 'Selected UBI device no longer maps to inactive mtd10.'}
    $v=Shell-OK ("cat "+$base+$name+"/mtd_num "+$base+$vol+"/name "+$base+$vol+"/reserved_ebs "+$base+$vol+"/usable_eb_size")
    $nums=@($v -split '\s+' | Where-Object {$_})
    if ($nums.Count -ne 4 -or $nums[0] -ne '10' -or $nums[1] -ne 'rootfs' -or $nums[2] -ne '216' -or $nums[3] -ne '126976') {throw 'Inactive UBI volume geometry does not match the G1 image.'}
    $mounts=Shell-OK 'cat /proc/mounts'
    $esc=[regex]::Escape($name)
    $block=[regex]::Escape('ubiblock'+$script:Bank1Ubi)
    if ($mounts -match ('(?im)^(?:/dev/)?(?:'+$esc+'(?:_[0-9]+|:[^\s]+)?|'+$block+'_[0-9]+)\s')) {throw 'A volume on the inactive UBI device is mounted; refusing to update it.'}
}
function Get-Bank1DeviceNumber {
    # Never invent a major/minor number. Read the selected volume's kernel metadata.
    Assert-Bank1Volume
    $vol='ubi'+$script:Bank1Ubi+'_0'
    $raw=Shell-OK ("cat /sys/class/ubi/$vol/dev")
    if ($raw -notmatch '^([0-9]{1,8}):([0-9]{1,8})$') {throw 'Unexpected UBI character-device number in sysfs.'}
    $major=[int]$Matches[1];$minor=[int]$Matches[2]
    if ($major -lt 1 -or $minor -lt 0) {throw 'Invalid UBI character-device number.'}
    return @{Major=$major;Minor=$minor}
}
function Assert-Bank1Node([string]$Path) {
    $expected=Get-Bank1DeviceNumber
    # Paths are limited to our standard or unique, generated alias names.
    if ($Path -notmatch '^/(?:dev/ubi[0-9]+_0|(?:dev|tmp)/chalak-ubi[0-9]+_0-[a-f0-9]{32})$') {throw 'Unexpected UBI node path.'}
    $type=Shell-OK ("if [ -c $Path ]; then echo char; else echo wrong; fi")
    if ($type -ne 'char') {throw 'UBI target is not a character device.'}
    $actual=Invoke-Shell ("stat -L -c '%t:%T' "+$Path) 15
    $major=-1;$minor=-1
    if ($actual.Code -eq 0 -and $actual.Output -match '^([0-9A-Fa-f]+):([0-9A-Fa-f]+)$') {
        $major=[Convert]::ToInt64($Matches[1],16)
        $minor=[Convert]::ToInt64($Matches[2],16)
    } else {
        # Old BusyBox may lack stat. Numeric long listing exposes the device numbers.
        $ls=Shell-OK ("ls -lnL "+$Path)
        if ($ls -match '^c\S*\s+\d+\s+\d+\s+\d+\s+(\d+)\s*,\s*(\d+)\s+') {
            $major=[long]$Matches[1];$minor=[long]$Matches[2]
        } else {throw 'Could not verify the device major/minor numbers.'}
    }
    if ($major -ne $expected.Major -or $minor -ne $expected.Minor) {throw 'The UBI node numbers do not match the inactive mtd10 volume.'}
}
function Ensure-Bank1Node {
    $expected=Get-Bank1DeviceNumber
    $vol='ubi'+$script:Bank1Ubi+'_0'
    $canonical='/dev/'+$vol
    $exists=Shell-OK ("if [ -e $canonical ] || [ -L $canonical ]; then echo exists; else echo absent; fi")
    if ($exists -eq 'exists') {
        Assert-Bank1Node $canonical
        return $canonical
    }
    if ($exists -ne 'absent') {throw 'Could not establish whether the canonical UBI node exists.'}
    $null=Shell-OK 'command -v mknod'
    Log "UBI volume node is absent. Kernel device numbers: $($expected.Major):$($expected.Minor)"
    # The canonical node may be on a read-only rootfs. Use a unique alias in /tmp if needed.
    $nonce=[Guid]::NewGuid().ToString('N')
    foreach($path in @($canonical,('/tmp/chalak-'+$vol+'-'+$nonce))) {
        Assert-Bank1Volume
        $expected=Get-Bank1DeviceNumber
        $command="if [ -e $path ] || [ -L $path ]; then false; else (umask 077; mknod $path c $($expected.Major) $($expected.Minor)); fi"
        $r=Invoke-Shell $command 20
        if ($r.Code -ne 0) {
            Log "Could not create node at $path; trying the alternate path if available."
            continue
        }
        $script:CreatedUbiNode=$path
        Assert-Bank1Node $path
        Log "Created and verified UBI character device: $path"
        return $path
    }
    throw 'Unable to create the missing UBI device node; no firmware write performed.'
}
function Remove-OwnUbiNode {
    if (-not $script:CreatedUbiNode) {return}
    # Remove only the node created in this run after verifying it still maps to mtd10.
    Assert-Bank1Node $script:CreatedUbiNode
    $null=Shell-OK ("rm -f "+$script:CreatedUbiNode)
    $script:CreatedUbiNode=$null
}
function Detach-OwnUbi {
    if (-not $script:Attached) {return}
    Assert-Bank1Volume
    $null=Shell-OK ("ubidetach /dev/ubi_ctrl -d "+$script:Bank1Ubi) 90
    $script:Attached=$false
}
function Read-BE32([byte[]]$Data,[int]$At) {
    return ([long]$Data[$At]*16777216+[long]$Data[$At+1]*65536+[long]$Data[$At+2]*256+[long]$Data[$At+3])
}
function Make-LogicalRoot {
    # Reconstruct the UBI volume from the supplied, exact-hash raw dump.
    # This avoids direct raw NAND writes to the root filesystem.
    $raw=[IO.File]::ReadAllBytes((Join-Path $FirmwareDir 'mtd11'))
    $leb=126976
    $out=New-Object byte[] (216*$leb)
    $ff=New-Object byte[] $leb
    for($i=0;$i -lt $ff.Length;$i++) {$ff[$i]=255}
    for($i=0;$i -lt 216;$i++) {[Array]::Copy($ff,0,$out,$i*$leb,$leb)}
    $seen=@{}
    for($off=0;$off -lt $raw.Length;$off+=131072) {
        if ((Read-BE32 $raw ($off+2048)) -ne 1430407457) {continue} # 0x55424921 UBI!
        if ((Read-BE32 $raw ($off+2056)) -ne 0) {continue}
        $lnum=[int](Read-BE32 $raw ($off+2060))
        if ($lnum -lt 0 -or $lnum -ge 216 -or $seen.ContainsKey($lnum)) {throw 'Invalid UBI logical block mapping.'}
        $seen[$lnum]=$true
        [Array]::Copy($raw,$off+4096,$out,$lnum*$leb,$leb)
    }
    if ($seen.Count -ne 189) {throw "Unexpected UBI block count: $($seen.Count)"}
    $name='g1-rootfs-'+[Guid]::NewGuid().ToString('N')+'.bin'
    $script:GeneratedFile=Join-Path $FirmwareDir $name
    [IO.File]::WriteAllBytes($script:GeneratedFile,$out)
    $actual=(Get-FileHash -LiteralPath $script:GeneratedFile -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -cne $LogicalHash) {throw 'Reconstructed logical firmware hash mismatch.'}
    Log 'G1 logical rootfs prepared and verified.'
    return @{Name=$name;Size=$out.Length;Hash=$LogicalHash}
}
function Get-ByteHash([byte[]]$Bytes) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try {return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-','').ToLowerInvariant()}
    finally {$sha.Dispose()}
}
function Get-StagingBytes {
    $mem=Shell-OK 'cat /proc/meminfo'
    $free=[regex]::Match($mem,'(?m)^MemFree:\s+(\d+)\s+kB')
    $available=[regex]::Match($mem,'(?m)^MemAvailable:\s+(\d+)\s+kB')
    if ($available.Success) {$free=$available}
    if (-not $free.Success) {throw 'Cannot determine available staging RAM.'}
    return ([long]$free.Groups[1].Value*1024)
}
function Assert-NoFlashWriter {
    $null=Shell-OK 'if command -v pidof >/dev/null 2>&1; then if pidof ubiupdatevol >/dev/null 2>&1 || pidof nandwrite >/dev/null 2>&1 || pidof flash_erase >/dev/null 2>&1; then false; else true; fi; else true; fi'
}
function Clear-OldInstallerFiles {
    Assert-InactiveBank1
    $before=Get-StagingBytes
    # Only regular, non-symlink RAM files named by our previous installer versions.
    # No system files, logs, configuration, flash devices, or entire directories.
    Assert-NoFlashWriter
    $removed=Shell-OK 'for p in /tmp/chalak-g1-rootfs-*.bin /tmp/chalak-image-*.bin /tmp/chalak-mtd9 /tmp/chalak-mtd13; do [ -f "$p" ] && [ ! -L "$p" ] || continue; case "$p" in /tmp/chalak-mtd9|/tmp/chalak-mtd13) ;; *) printf "%s\n" "$p" | grep -Eq "^/tmp/chalak-(g1-rootfs|image)-[0-9a-f]{32}\.bin$" || continue;; esac; rm -f "$p" || { echo cleanup_failed; break; }; printf "%s\n" "$p"; done; true' 30
    if ($removed -match '(?m)^cleanup_failed$') {throw 'Could not remove an old installer RAM file.'}
    if ($removed) {foreach($line in ($removed -split '[\r\n]+')) {if($line) {Log "Removed old installer RAM file: $line"}}}
    else {Log 'No old installer RAM files found.'}
    $after=Get-StagingBytes
    Log ("RAM available before cleanup: {0:N1} MiB; after cleanup: {1:N1} MiB" -f ($before/1MB),($after/1MB))
}
function Read-TransferMarker([string]$Pattern,[int]$Seconds=15) {
    if ($null -eq $script:Stream) {throw 'Telnet connection closed.'}
    $oldTimeout=$script:Stream.ReadTimeout
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $buf=New-Object byte[] 4096
    $pending=''
    try {
        while ($watch.Elapsed.TotalSeconds -lt $Seconds) {
            $remaining=[int][Math]::Max(1,($Seconds*1000-$watch.ElapsedMilliseconds))
            $script:Stream.ReadTimeout=$remaining
            $n=$script:Stream.Read($buf,0,$buf.Length)
            if ($n -le 0) {throw 'Telnet disconnected during acknowledged upload.'}
            $pending+=Convert-Packet $buf $n
            $m=[regex]::Match($pending,$Pattern)
            if ($m.Success) {return $m}
            if ($pending.Length -gt 65536) {$pending=$pending.Substring($pending.Length-4096)}
        }
        throw 'Timed out waiting for the Telnet receiver acknowledgment.'
    } finally {if ($null -ne $script:Stream) {$script:Stream.ReadTimeout=$oldTimeout}}
}
function Receive-EncodedBlock([string]$TextPath,[string]$Encoded,[int]$LineWidth) {
    # Never paste a multiline here-document into this device's small terminal.
    # A shell read-loop consumes exactly one record and acknowledges it.
    $tag=[Guid]::NewGuid().ToString('N')
    $ready='__CH_RX_READY_'+$tag+'__'
    $ack='__CH_RX_ACK_'+$tag+'__'
    $done='__CH_RX_DONE_'+$tag+'__'
    $stop='CHALAK_STOP_'+$tag
    # Positive length acknowledges only a successfully appended record.
    # Prefix data so that it cannot become a shell command if the read loop exits.
    $command=('printf ''\n{0}\n''; n=0; while IFS= read -r line; do [ -n "$line" ] || continue; [ "$line" = "{1}" ] && break; n=$((n+1)); case "$line" in CHD:*) data=${{line#CHD:}}; if printf ''%s\n'' "$data" >> {2}; then len=${{#data}}; else len=0; fi;; *) len=0;; esac; printf ''\n{3}:%s:%s\n'' "$n" "$len"; done; printf ''\n{4}\n''' -f $ready,$stop,$TextPath,$ack,$done)
    $open=$true
    try {
        Send-Text $command
        $null=Read-TransferMarker ('(?m)^'+[regex]::Escape($ready)+'\r?\n') 15
        $seq=0
        for ($i=0;$i -lt $Encoded.Length;$i+=$count) {
            $count=[Math]::Min($LineWidth,$Encoded.Length-$i)
            $line=$Encoded.Substring($i,$count)
            $seq++
            Send-Text ('CHD:'+$line)
            $m=Read-TransferMarker ('(?m)^'+[regex]::Escape($ack)+':([0-9]+):([0-9]+)\r?\n') 15
            if ([int]$m.Groups[1].Value -ne $seq -or [int]$m.Groups[2].Value -ne $count) {
                throw "Telnet record $seq was incomplete; expected $count characters, received $($m.Groups[2].Value)."
            }
        }
        Send-Text $stop
        $null=Read-TransferMarker ('(?m)^'+[regex]::Escape($done)+'\r?\n') 15
        $open=$false
    } finally {
        if ($open -and $null -ne $script:Stream) {
            # Resynchronize only on our unique end marker; otherwise close the
            # connection instead of feeding commands to a live data receiver.
            try {
                Send-Text $stop
                $null=Read-TransferMarker ('(?m)^'+[regex]::Escape($done)+'\r?\n') 15
            } catch {Close-Shell}
        }
    }
}
function Send-VerifiedBlock([byte[]]$Bytes,[int]$Offset,[int]$Count,[string]$TextPath,[string]$PartPath) {
    $piece=New-Object byte[] $Count
    [Array]::Copy($Bytes,$Offset,$piece,0,$Count)
    $expected=Get-ByteHash $piece
    $encoded=[Convert]::ToBase64String($piece)
    $widths=@(@(768,384,192) | Where-Object {$_ -le $script:AckRecordWidth})
    for ($attempt=0;$attempt -lt $widths.Count;$attempt++) {
        try {
            if ($null -eq $script:Stream) {throw 'Cannot retry without a synchronized Telnet session.'}
            $null=Shell-OK (": > $TextPath && : > $PartPath") 15
            Receive-EncodedBlock $TextPath $encoded $widths[$attempt]
            $null=Shell-OK ("base64 -d < $TextPath > $PartPath") 30
            if ((Get-RemoteHash $PartPath) -cne $expected) {throw 'Decoded block SHA256 mismatch.'}
            if ($widths[$attempt] -lt $script:AckRecordWidth) {
                $script:AckRecordWidth=$widths[$attempt]
                Log "Using smaller acknowledged records: $script:AckRecordWidth characters."
            }
            return
        } catch {
            if ($_.Exception.Message -match 'Shell command timed out|Maintenance shell disconnected') {Close-Shell;throw}
            if ($null -eq $script:Stream -or $attempt -eq $widths.Count-1) {throw}
            Log ("Retrying ONLY uncommitted block at byte {0}: {1}" -f $Offset,$_.Exception.Message)
        }
    }
}
function Transfer([string]$Name,[string]$Hash) {
    if ($Name -notmatch '^[A-Za-z0-9._-]+$') {throw 'Unexpected file name.'}
    $bytes=[IO.File]::ReadAllBytes((Join-Path $FirmwareDir $Name))
    return (Transfer-Bytes $bytes $Hash $Name)
}
function Transfer-Bytes([byte[]]$bytes,[string]$Hash,[string]$Name) {
    Assert-InactiveBank1
    if ((Get-ByteHash $bytes) -cne $Hash) {throw 'Local image hash mismatch before Telnet transfer.'}
    $freeBytes=Get-StagingBytes
    if ($freeBytes -lt ([long]$bytes.Length+4194304)) {throw ("Insufficient staging RAM: {0:N1} MiB available, {1:N1} MiB needed." -f ($freeBytes/1MB),(($bytes.Length+4194304)/1MB))}
    $path='/tmp/chalak-image-'+[Guid]::NewGuid().ToString('N')+'.bin'
    $null=Shell-OK ("if [ -e $path ] || [ -L $path ]; then false; else (umask 077; : > $path); fi")
    $script:RemoteTemp=$path
    Log ("Transferring $Name DIRECTLY over Telnet: "+$bytes.Length+' bytes. No FTP server required.')
    $null=Shell-OK 'test "$(printf YQ== | base64 -d)" = a' 15
    $textPath='/tmp/chalak-image-'+[Guid]::NewGuid().ToString('N')+'.bin'
    $partPath='/tmp/chalak-image-'+[Guid]::NewGuid().ToString('N')+'.bin'
    $null=Shell-OK ("if [ -e $textPath ] || [ -L $textPath ] || [ -e $partPath ] || [ -L $partPath ]; then false; else (umask 077; : > $textPath && : > $partPath); fi") 15
    $null=Shell-OK '_chalak_tty=$(stty -g) && stty -echo' 15
    try {
        # Small digest-verified batches; each line waits for the receiver ACK.
        # The base64 and decoded scratch files are reused, never accumulated.
        $block=98304
        $nextReport=0
        for ($offset=0;$offset -lt $bytes.Length;$offset+=$count) {
            $count=[Math]::Min($block,$bytes.Length-$offset)
            Send-VerifiedBlock $bytes $offset $count $textPath $partPath
            # Commit only after the decoded block's SHA256 was verified.
            # Do not retry if this append is uncertain, to prevent duplicate data.
            $null=Shell-OK ("cat $partPath >> $path") 30
            $done=$offset+$count
            if ($offset -eq 0 -or $done -ge $nextReport -or $done -eq $bytes.Length) {
                $sizeCheck=('test "$(wc -c < {0})" -eq {1}' -f $path,$done)
                $null=Shell-OK $sizeCheck 45
                $pct=[Math]::Floor(100.0*$done/$bytes.Length)
                Log ("Telnet upload: {0}% ({1}/{2} bytes)" -f $pct,$done,$bytes.Length)
                $nextReport=$done+1048576
            }
        }
    } finally {
        if ($null -ne $script:Stream) {
            try {$null=Shell-OK 'stty "$_chalak_tty"' 10} catch {Log 'Could not restore terminal echo.'}
            try {$null=Shell-OK ("rm -f $textPath $partPath") 15} catch {Log 'Could not clean transfer scratch files; the next run will remove them.'}
        }
    }
    if ((Get-RemoteHash $path) -cne $Hash) {throw 'Transferred chunk SHA256 mismatch. Stopping; no activation will be requested.'}
    Log 'Telnet upload complete: SHA256 verified.'
    return $path
}
function Remove-Temp {
    if ($script:RemoteTemp) {
        Assert-InactiveBank1
        $null=Shell-OK ('rm -f '+$script:RemoteTemp)
        $script:RemoteTemp=$null
        $script:KeepRemoteTemp=$false
    }
}
function Compress-Root([string]$Path) {
    $inputFile=[IO.File]::OpenRead($Path)
    $mem=New-Object IO.MemoryStream
    $zip=$null
    try {
        $zip=[IO.Compression.GZipStream]::new($mem,[IO.Compression.CompressionMode]::Compress,$true)
        try {$inputFile.CopyTo($zip)} finally {$zip.Dispose();$zip=$null}
        $data=$mem.ToArray()
        return ,$data
    } finally {if ($null -ne $zip) {$zip.Dispose()};$inputFile.Dispose();$mem.Dispose()}
}
function Start-RootStream([string]$VolumePath,[long]$Size) {
    Assert-Bank1Node $VolumePath
    $nonce=[Guid]::NewGuid().ToString('N')
    $fifo='/tmp/chalak-root-stream-'+$nonce
    $outlog='/tmp/chalak-root-stream-log-'+$nonce
    $null=Shell-OK ("if [ -e $fifo ] || [ -L $fifo ] || [ -e $outlog ] || [ -L $outlog ]; then false; else (umask 077; mkfifo $fifo && : > $outlog); fi") 15
    $script:RootPipe=$fifo
    $script:RootStreamLog=$outlog
    $script:RootStreamOpen=$true
    $script:Wrote=$true
    $script:LastWrite="mtd10 ($VolumePath rootfs)"
    Log 'Starting bounded-RAM UBI update on inactive bank 1. Do not disconnect power.'
    # FD 3 stays open in the maintenance shell across chunks. The background
    # decoder receives EOF only when FD 3 closes. No raw NAND wipe is used.
    $command=('(gzip -dc < {0} | ubiupdatevol -s {1} {2} -) > {3} 2>&1 & _chalak_ubi_pid=$!; exec 3> {0}; kill -0 "$_chalak_ubi_pid"' -f $fifo,$Size,$VolumePath,$outlog)
    $null=Shell-OK $command 45
}
function Finish-RootStream {
    $command=('exec 3>&-; wait "$_chalak_ubi_pid"; _chalak_ubi_rc=$?; cat {0}; test "$_chalak_ubi_rc" -eq 0' -f $script:RootStreamLog)
    $r=Invoke-Shell $command 600
    $script:RootStreamOpen=$false
    if ($r.Code -ne 0) {throw "Streaming UBI update failed: $($r.Output.Substring(0,[Math]::Min(300,$r.Output.Length)))"}
}
function Remove-RootStreamPaths {
    if ($script:RootStreamOpen) {return}
    if ($script:RootPipe -and $script:RootStreamLog) {
        Assert-InactiveBank1
        $null=Shell-OK ("rm -f "+$script:RootPipe+' '+$script:RootStreamLog) 15
        $script:RootPipe=$null
        $script:RootStreamLog=$null
    }
}
function Find-RetainedRoot([long]$PackedSize,[string]$PackedHash,[string]$RootHash) {
    Assert-InactiveBank1
    Assert-NoFlashWriter
    Log 'Searching for the completed upload from the previous run. No temporary files will be removed.'
    $listing=Shell-OK 'for p in /tmp/chalak-image-*.bin; do [ -f "$p" ] && [ ! -L "$p" ] || continue; printf "%s\n" "$p"; done; true' 20
    foreach($line in ($listing -split '[\r\n]+')) {
        $path=$line.Trim()
        if ($path -notmatch '^/tmp/chalak-image-[a-f0-9]{32}\.bin$') {continue}
        $len=Shell-OK ('wc -c < '+$path) 45
        if ($len -notmatch '^\s*(\d+)\s*$') {continue}
        # 17,985,577 bytes is the completed gzip file reported by the last run.
        if ([long]$Matches[1] -ne $PackedSize -and [long]$Matches[1] -ne 17985577) {continue}
        $remoteHash=Get-RemoteHash $path
        if ($remoteHash -ceq $PackedHash) {Log 'Retained compressed file matches the local gzip SHA256.'}
        else {Log 'Retained gzip bytes differ; checking exact decompressed rootfs hash.'}
        $r=Invoke-Shell ("gzip -dc $path | sha256sum") 300
        $m=[regex]::Match($r.Output,'(?im)^\s*([0-9a-f]{64})\s+')
        if ($r.Code -eq 0 -and $m.Success -and $m.Groups[1].Value.ToLowerInvariant() -ceq $RootHash) {
            $script:RemoteTemp=$path
            $script:KeepRemoteTemp=$true
            Log "REUSING VERIFIED ROOTFS: $path. NO RE-UPLOAD."
            return $path
        }
    }
    return $null
}
function Write-Root($Logical,[string]$VolumePath) {
    # Verify both the actual gzip decoder and stdin-size support without writing.
    $null=Shell-OK 'test "$(printf H4sIAAAAAAAA/0sEAEO+t+gBAAAA | base64 -d | gzip -dc)" = a' 15
    $help=Invoke-Shell 'ubiupdatevol --help 2>&1' 15
    if ($help.Output -notmatch '(?i)(--size|-s[ ,]+<*size)') {$help=Invoke-Shell 'ubiupdatevol -h 2>&1' 15}
    if ($help.Output -notmatch '(?i)(--size|-s[ ,]+<*size)') {throw 'This ubiupdatevol does not advertise input size support; cannot safely use compressed input.'}
    $logicalPath=Join-Path $FirmwareDir $Logical.Name
    if ((Get-FileHash -LiteralPath $logicalPath -Algorithm SHA256).Hash.ToLowerInvariant() -cne $Logical.Hash) {throw 'Logical image changed before compression.'}
    [byte[]]$packed=Compress-Root $logicalPath
    $packedHash=Get-ByteHash $packed
    # Verify a local decompression of the exact gzip bytes before any write.
    $verifyMem=[IO.MemoryStream]::new($packed)
    $decoder=[IO.Compression.GZipStream]::new($verifyMem,[IO.Compression.CompressionMode]::Decompress)
    $sha=[Security.Cryptography.SHA256]::Create()
    try {$decodedHash=([BitConverter]::ToString($sha.ComputeHash($decoder))).Replace('-','').ToLowerInvariant()}
    finally {$sha.Dispose();$decoder.Dispose();$verifyMem.Dispose()}
    if ($decodedHash -cne $Logical.Hash) {throw 'Compressed image failed local decompression hash check.'}
    Log ("Rootfs compressed: {0:N1} MiB -> {1:N1} MiB" -f ($Logical.Size/1MB),($packed.Length/1MB))
    $temp=Find-RetainedRoot $packed.Length $packedHash $Logical.Hash
    if (-not $temp) {
        Log 'No complete matching rootfs was found in the modem RAM. A new upload may take about 38 minutes.'
        $resume=Read-Host 'Type UPLOAD to explicitly allow a new upload, or press Enter to stop without deleting any retained files'
        if ($resume -cne 'UPLOAD') {throw 'No upload requested. Nothing was erased or re-uploaded.'}
        Clear-OldInstallerFiles
    }
    $free=Get-StagingBytes
    if ($temp -or $free -ge ([long]$packed.Length+6291456)) {
        if (-not $temp) {
            Log 'Using verified compressed staging in RAM.'
            $temp=Transfer-Bytes $packed $packedHash 'compressed-rootfs'
            $script:KeepRemoteTemp=$true
        }
        $check=Shell-OK ("gzip -dc $temp | sha256sum") 300
        $match=[regex]::Match($check,'(?im)^\s*([0-9a-f]{64})\s+')
        if (-not $match.Success -or $match.Groups[1].Value.ToLowerInvariant() -cne $Logical.Hash) {throw 'Decompressed remote rootfs SHA256 mismatch.'}
        Assert-Bank1Node $VolumePath
        Assert-NoFlashWriter
        $script:Wrote=$true
        $script:LastWrite="mtd10 ($VolumePath rootfs)"
        Log 'Writing verified compressed rootfs into inactive bank 1.'
        $null=Shell-OK ("gzip -dc $temp | ubiupdatevol -s $($Logical.Size) $VolumePath -") 600
    } else {
        $null=Shell-OK 'command -v mkfifo && command -v cat' 15
        Log ("Full compressed staging will not fit ({0:N1} MiB RAM); using verified 512 KiB chunks." -f ($free/1MB))
        $chunkSize=524288
        for($offset=0;$offset -lt $packed.Length;$offset+=$count) {
            $count=[Math]::Min($chunkSize,$packed.Length-$offset)
            $piece=New-Object byte[] $count
            [Array]::Copy($packed,$offset,$piece,0,$count)
            $pieceHash=Get-ByteHash $piece
            # Every compressed piece is verified before it enters the UBI stream.
            $temp=Transfer-Bytes $piece $pieceHash 'compressed-rootfs-chunk'
            if ($offset -eq 0) {Start-RootStream $VolumePath $Logical.Size}
            $null=Shell-OK ("cat $temp >&3") 90
            Remove-Temp
            $done=$offset+$count
            Log ("Rootfs stream: {0}% ({1}/{2} compressed bytes)" -f ([Math]::Floor(100.0*$done/$packed.Length)),$done,$packed.Length)
        }
        Finish-RootStream
        Remove-RootStreamPaths
    }
}
function Write-Component($Item) {
    Assert-InactiveBank1
    $dev='/dev/'+$Item.Name
    if ((Get-RemoteHash $dev) -ceq $Item.Hash) {Log "$($Item.Name) already matches. Skipped.";return}
    if (-not (($Item.Name -eq 'mtd8' -and $Item.Source -eq 'mtd9' -and $Item.Hash -ceq $KernelHash) -or ($Item.Name -eq 'mtd12' -and $Item.Source -eq 'mtd13' -and $Item.Hash -ceq $TkHash))) {throw 'Unexpected component source/target pair.'}
    $src='/dev/'+$Item.Source
    if ((Get-RemoteHash $src) -cne $Item.Hash) {throw "Active read-only source differs: $src"}
    if ((Get-StagingBytes) -lt ([long]$Item.Size+4194304)) {throw 'Not enough RAM to stage the matching active-bank component.'}
    $path='/tmp/chalak-image-'+[Guid]::NewGuid().ToString('N')+'.bin'
    $null=Shell-OK ("if [ -e $path ] || [ -L $path ]; then false; else (umask 077; : > $path); fi")
    $script:RemoteTemp=$path
    $script:KeepRemoteTemp=$false
    Log "Reading exact matching $src into RAM locally on the modem; no network upload."
    $null=Shell-OK ("cat $src > $path") 90
    $null=Shell-OK ('test "$(wc -c < {0})" -eq {1}' -f $path,$Item.Size) 45
    if ((Get-RemoteHash $path) -cne $Item.Hash) {throw 'Modem-local component SHA256 mismatch.'}
    Assert-InactiveBank1
    Assert-NoFlashWriter
    $script:Wrote=$true
    $script:LastWrite=$Item.Name
    Log "Writing inactive $($Item.Name)..."
    $null=Shell-OK ("flash_erase $dev 0 0 && nandwrite -p $dev $path") 600
    if ((Get-RemoteHash $dev) -cne $Item.Hash) {throw "Read-back hash mismatch on $($Item.Name)."}
    Log "$($Item.Name) verified after write."
    Remove-Temp
}
try {
    Log 'G1 installer - RESUME VERIFIED UPLOAD / inactive bank 1 only'
    Log 'Unofficial G1 rootfs image; bootability and unlock are not guaranteed.'
    Log 'This does NOT install the rejected PLDT PRG packages.'
    Log 'Bank 2 remains unchanged. Bank 1 will be overwritten. No automatic backup; make a separate verified backup first.'
    Init-TargetLock
    Wait-Shell 60
    Assert-InactiveBank1
    foreach($check in @(@{Name='mtd9';Hash=$KernelHash},@{Name='mtd11';Hash=$OldRootHash},@{Name='mtd13';Hash=$TkHash})) {
        if ((Get-RemoteHash ('/dev/'+$check.Name)) -cne $check.Hash) {throw "Unexpected active firmware: $($check.Name)"}
    }
    foreach ($item in $Sources) {
        $local=Join-Path $FirmwareDir $item.Name
        if (-not (Test-Path -LiteralPath $local -PathType Leaf)) {throw "Missing file: $local"}
        if ((Get-Item -LiteralPath $local).Length -ne $item.Size) {throw "Unexpected source size: $local"}
        if ((Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLowerInvariant() -cne $item.Hash) {throw "Source SHA256 mismatch: $local"}
        Log "Local source verified: $($item.Name)"
    }
    $tools='command -v sha256sum && command -v base64 && command -v cat && command -v gzip && command -v grep && command -v stty && command -v wc && command -v flash_erase && command -v nandwrite && command -v ubiattach && command -v ubidetach && command -v ubiupdatevol'
    $r=Invoke-Shell $tools 15
    if ($r.Code -ne 0) {throw 'Required safe UBI and NAND tools are not all installed. No firmware writes made.'}
    Assert-NoFlashWriter
    $logical=Make-LogicalRoot
    Log 'Write target: inactive Bank 1 only. No automatic backup. Confirm that you have a verified recovery path.'
    $consent=Read-Host 'Type STAGE to authorize inactive Bank 1 writes, or press Enter to cancel'
    if ($consent -cne 'STAGE') {Log 'Cancelled before firmware write.';exit 2}
    Log 'Installing on inactive Bank 1 only. Do not disconnect power.'
    Select-Bank1Ubi
    $volumePath=Ensure-Bank1Node
    Log "Verified inactive rootfs device: $volumePath (mtd10)"
    if ((Get-RemoteHash $volumePath) -ceq $LogicalHash) {Log 'Inactive rootfs is already verified; skipping upload and write.'} else {Write-Root $logical $volumePath}
    Assert-Bank1Node $volumePath
    if ((Get-RemoteHash $volumePath) -cne $LogicalHash) {throw 'Read-back logical rootfs SHA256 mismatch. No boot switch requested.'}
    Log 'Rootfs read-back SHA256 matches.'
    Remove-OwnUbiNode
    Detach-OwnUbi
    # Leave an attachment that existed before this run intact.
    Remove-Temp
    Write-Component $Targets[0]
    Write-Component $Targets[2]
    Assert-InactiveBank1
    foreach($check in @(@{Name='mtd9';Hash=$KernelHash},@{Name='mtd11';Hash=$OldRootHash},@{Name='mtd13';Hash=$TkHash})) {
        if ((Get-RemoteHash ('/dev/'+$check.Name)) -cne $check.Hash) {throw "Active bank unexpectedly changed: $($check.Name)"}
    }
    $script:Staged=$true
    Log 'BANK 1 WRITTEN AND VERIFIED. Bank 2 is still active and intact.'
    Log 'STAGE SUCCESS. Run G1_Bank1_Activate.bat separately to validate and register the staged image.'
    Log 'No boot-selection request or reboot was issued.'
    Log "Installation log: $RunDir"
    exit 0
} catch {
    Log ("STOP: "+$_.Exception.Message)
    if ($script:Staged) {Log 'Inactive bank was staged; boot activation was NOT confirmed.'}
    elseif ($script:Wrote) {Log "Write was attempted on $script:LastWrite. Do not activate; original active bank was not targeted."}
    else {Log 'No firmware image write was attempted.'}
    Log "Installation log: $RunDir"
    exit 1
} finally {
    if ($script:RootStreamOpen -and $null -ne $script:Stream) {
        try {
            # EOF aborts an incomplete inactive-volume update, without touching bank 2.
            $null=Invoke-Shell 'exec 3>&-; wait "$_chalak_ubi_pid"' 45
            $script:RootStreamOpen=$false
        } catch {Log 'Could not confirm completion/abort of the UBI stream; do not activate or detach it.';Close-Shell}
    }
    if ($script:RootPipe -and -not $script:RootStreamOpen -and $null -ne $script:Stream) {
        try {Remove-RootStreamPaths} catch {Log 'Could not confirm temporary stream path cleanup.'}
    }
    if ($script:RemoteTemp -and -not $script:KeepRemoteTemp -and -not $script:Wrote -and $null -ne $script:Stream) {
        try {Remove-Temp} catch {Log 'Could not confirm temporary RAM file cleanup; restart only the target modem before retrying.'}
    }
    # Remove only our verified temporary node; do not touch an existing device node.
    if ($script:CreatedUbiNode -and $null -ne $script:Stream) {
        try {Remove-OwnUbiNode} catch {Log 'Could not confirm cleanup of the created UBI node.'}
    }
    # Detach only the verified inactive UBI attachment during cleanup, never reboot here.
    if ($script:Attached -and $null -ne $script:Stream) {
        try {
            Detach-OwnUbi
        } catch {Log 'Could not confirm inactive UBI cleanup; do not activate manually.'}
    }
    Close-Shell
    if ($script:GeneratedFile -and (Test-Path -LiteralPath $script:GeneratedFile)) {Remove-Item -LiteralPath $script:GeneratedFile -Force -ErrorAction SilentlyContinue}
}
