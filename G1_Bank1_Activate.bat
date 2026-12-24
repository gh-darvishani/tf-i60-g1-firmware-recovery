@echo off
setlocal DisableDelayedExpansion
set "MODEM_BATCH=%~f0"
powershell.exe -NoLogo -NoProfile -Command "$ErrorActionPreference='Stop'; try { $s=Get-Content -LiteralPath $env:MODEM_BATCH -Raw; $p=$s.IndexOf(('###'+'POWERSHELL###')); if($p -lt 0){throw 'PowerShell marker missing.'}; $code=$s.Substring($p+16); $tokens=$null; $errors=$null; $null=[System.Management.Automation.Language.Parser]::ParseInput($code,[ref]$tokens,[ref]$errors); if($errors.Count -gt 0){foreach($e in $errors){Write-Host ('Parse error at line '+$e.Extent.StartLineNumber+': '+$e.Message) -ForegroundColor Red}; exit 1}; & ([scriptblock]::Create($code)) } catch { Write-Host ('ERROR: '+$_.Exception.Message) -ForegroundColor Red; exit 1 }"
set "RESULT=%ERRORLEVEL%"
echo.
echo Exit code: %RESULT%
echo Activation log folder: logs\activation beside this BAT
if not "%RESULT%"=="0" echo Activation stopped or not confirmed. Review the log.
pause
exit /b %RESULT%
###POWERSHELL###
$ErrorActionPreference='Stop'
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
$RunDir=Join-Path (Join-Path $RepoDir 'logs\activation') (Get-Date -Format 'yyyyMMdd-HHmmss')
$null=New-Item -ItemType Directory -Path $RunDir -Force
$Log=Join-Path $RunDir 'G1_Bank1_Activate.log'
$script:Client=$null
$script:Stream=$null
$script:TelnetState=0
$script:TelnetVerb=0
$script:Attached=$false
$script:Bank1Ubi=$null
$script:CreatedUbiNode=$null
$script:TempDir=$null
$script:WriteAttempted=$false
$script:WriteVerified=$false
$KernelHash='c6d4f3a26666db2b422d0fa87060730a32a35fecdfda1c281bb4126ca3d1ab0f'
$TkHash='807fc4eb0f3b8111654baf9cec5a76167d6654b8972dad94e3e674ee74cb52b5'
$LogicalHash='31f8e580423c21d1b7ffcb683197787f5510e03fa7fac9e31001069fda01cf14'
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
    if ($r.Code -ne 0) {
        $display=$Command -replace "[A-Za-z0-9+/=]{80,}","[binary data omitted]"
        throw "Shell error ($($r.Code)) during [$display]: $($r.Output.Substring(0,[Math]::Min(300,$r.Output.Length)))"
    }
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
        @{Name='mtd5';Hex='00100000';Label='cmnnv'},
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
function Get-ByteHash([byte[]]$Bytes) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try {return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-','').ToLowerInvariant()}
    finally {$sha.Dispose()}
}
function Assert-NoFlashWriter {
    $null=Shell-OK 'if command -v pidof >/dev/null 2>&1; then if pidof ubiupdatevol >/dev/null 2>&1 || pidof nandwrite >/dev/null 2>&1 || pidof flash_erase >/dev/null 2>&1; then false; else true; fi; else true; fi'
}

# A temporary copy of the exact vendor nvutil is patched in RAM, not on flash.
# Its new main calls vendor nv_read/nv_write on record type 23, offset 0, length 360.
# The patched helper also computes Adler32 (initial value 0) across the inactive physical rootfs.
function New-Helper {
    Log 'Checking exact installed native tool and library.'
    if ((Get-RemoteHash '/usr/bin/nvutil') -cne 'dc65d8ddb860318a0b9ddb495a40f86134eb97aa2ea783d33a89836a4744fca5') {throw 'Exact nvutil binary differs. No metadata write.'}
    Log 'Verified /usr/bin/nvutil.'
    if ((Get-RemoteHash '/lib/libnvm.so') -cne 'e83508ca748e36a89a77b3ef917864142dd105764aa9b7dc15e563cc85025f31') {throw 'Exact libnvm build differs. No metadata write.'}
    Log 'Verified /lib/libnvm.so.'
    $script:TempDir='/tmp/g1-activate-'+[Guid]::NewGuid().ToString('N')
    $null=Shell-OK ("(umask 077; mkdir $script:TempDir)")
    $Helper=$script:TempDir+'/helper'
    $null=Shell-OK ("(umask 077; : > $Helper)")
    Log 'Building temporary helper by concatenation; no dd conv=notrunc required.'
    $null=Shell-OK ('dd if=/usr/bin/nvutil bs=4 skip=0 count=429 >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 1716' -f $Helper) 15
    $null=Shell-OK ('printf %s ''AACH1A=='' | base64 -d >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 1720' -f $Helper) 15
    $null=Shell-OK ('dd if=/usr/bin/nvutil bs=4 skip=430 count=71 >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 2004' -f $Helper) 15
    $null=Shell-OK ('printf %s ''8EEt6VrfTeIDAFDjUwAAGghAkeUEUJHlBQCg4Ycfj+LkxQjjPP8v4QAAUOMOAAAKBQCg4YMfj+LkxQjjPP8v4QAAUOMmAAAKBQCg4X8fj+LkxQjjPP8v4QAAUOM/AAAaBACg4UAAAOs9AADqFwCg4w0QoOEAIKDj'' | base64 -d >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 2124' -f $Helper) 15
    $null=Shell-OK ('printf %s ''Wj+g40TGCOM8/y/hAABQ4zQAALoEAKDhBx2P4mjGCOM8/y/hAABQ4y4AAAoAYKDhDQCg4QEQoONaL6DjBjCg4SDGCOM8/y/hAHCg4QYAoOEIxgjjPP8v4QAAUOMhAAAaWg9X4x8AABocAADqBACg4Vsfj+Joxgjj'' | base64 -d >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 2244' -f $Helper) 15
    $null=Shell-OK ('printf %s ''PP8v4QAAUOMYAAAKAGCg4Q0AoOEBEKDjWi+g4wYwoOE4xgjjPP8v4QBwoOEGAKDhCMYI4zz/L+EAAFDjCwAAGloPV+MJAAAaFwCg4w0QoOEAIKDjWj+g41DGCOM8/y/hAABQ4wEAALoAAKDjAAAA6gEAoONa343i'' | base64 -d >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 2364' -f $Helper) 15
    $null=Shell-OK ('printf %s ''8IG96PBHLekB2k3i4BCP4mjGCOM8/y/hAABQ4yoAAAoAQKDhAFCg4wBgoOMAcKDjAIAA4+CBQOPxrw/jDQCg4QEQoOMBKqDjBDCg4TjGCOM8/y/hAQpQ4xgAABoNkKDhAQqN4gEw2eQDUIXgCgBV4QpQRSAFYIbg'' | base64 -d >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 2484' -f $Helper) 15
    $null=Shell-OK ('printf %s ''CgBW4QpgRiAAAFnh9v//GgF6h+IIAFfh6f//OgQAoOEIxgjjPP8v4QAAUOMIAAAaSACP4gYYheEUxgjjPP8v4QAAoOMDAADqBACg4QjGCOM8/y/hAQCg4wHajeLwh73ocmVhZAAAAKB3cml0ZQAAAGhhc2gAAACg'' | base64 -d >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 2604' -f $Helper) 15
    $null=Shell-OK ('printf %s ''d2IAAHJiAABBRExFUj0lMDh4CgA='' | base64 -d >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 2624' -f $Helper) 15
    $null=Shell-OK ('dd if=/usr/bin/nvutil bs=4 skip=656 count=34915 >> {0}' -f $Helper) 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 142284' -f $Helper) 15
    if ((Get-RemoteHash $Helper) -cne '5013ca729926882b6cc5d84fd33cbc8f3f26cab64117e2301f631e022dde2893') {throw 'Temporary helper hash mismatch. No metadata write.'}
    $null=Shell-OK ("chmod 700 $Helper")
    Log 'Temporary executable verified: exact expected SHA256.'
    return $Helper
}
function Write-BE32([byte[]]$Data,[int]$At,[long]$Value) {
    if ($Value -lt 0 -or $Value -gt 4294967295L) {throw '32-bit value out of range.'}
    for ($i=0;$i -lt 4;$i++) {$Data[$At+$i]=[byte](($Value -shr (24-8*$i)) -band 255)}
}
function Get-Adler([byte[]]$Data,[int]$At,[int]$Count) {
    [long]$a=0;[long]$b=0
    for ($i=$At;$i -lt $At+$Count;$i++) {$a=($a+$Data[$i])%65521;$b=($b+$a)%65521}
    return (($b -shl 16) -bor $a)
}
function Read-Metadata([string]$Helper) {
    $file=$script:TempDir+'/current.bin'
    $null=Shell-OK ("$Helper read $file") 60
    $null=Shell-OK ('test "$(wc -c < {0})" -eq 360' -f $file) 20
    $r=Shell-OK ("base64 < $file | tr -d '\n\r'") 20
    $m=[regex]::Match($r,'(?m)^\s*([A-Za-z0-9+/]{480})\s*$')
    if (-not $m.Success) {throw 'Metadata read did not return 360 exact bytes.'}
    [byte[]]$bytes=[Convert]::FromBase64String($m.Groups[1].Value)
    if ($bytes.Length -ne 360 -or (Get-RemoteHash $file) -cne (Get-ByteHash $bytes)) {throw 'Metadata read transport integrity check failed.'}
    return ,$bytes
}
function Assert-OldMetadata([byte[]]$Data) {
    if ($Data.Length -ne 360) {throw 'Unexpected record length.'}
    # First six records only: K1,K2,FS1,FS2,TK1,TK2.
    # Exact numeric constants are generated from the original verified device headers below.
    $expectedSizes=@(0,0x281fe0,0,0x1860000,0,0x3157fb)
    $expectedCrc=@(0,[Convert]::ToInt64('3a9f5506',16),0,[Convert]::ToInt64('f5d8a6e7',16),0,[Convert]::ToInt64('73cc99c2',16))
    $magic=[Convert]::ToInt64('cafebabe',16)
    for ($i=0;$i -lt 6;$i++) {
        $o=36*$i;$valid=($i%2 -eq 1)
        $expectedMagic=if ($valid) {$magic} else {0}
        $expectedLength=if ($valid) {36} else {0}
        if ((Read-BE32 $Data $o) -ne (Get-Adler $Data ($o+4) 32) -or
            (Read-BE32 $Data ($o+4)) -ne $expectedMagic -or
            (Read-BE32 $Data ($o+8)) -ne $expectedLength -or
            (Read-BE32 $Data ($o+16)) -ne $expectedCrc[$i] -or
            (Read-BE32 $Data ($o+20)) -ne $expectedSizes[$i] -or
            (Read-BE32 $Data ($o+12)) -lt 1 -or (Read-BE32 $Data ($o+12)) -gt 1000000) {throw "Metadata record $i does not match the confirmed old layout; no write."}
        for($j=24;$j -lt 36;$j++){if($Data[$o+$j] -ne 0){throw "Unexpected reserved data in record $i."}}
    }
}
function Make-NewMetadata([byte[]]$Old,[long]$RootAdler) {
    Assert-OldMetadata $Old
    [byte[]]$new=$Old.Clone()
    foreach($i in @(0,2,4)) {
        $at=$i*36;$other=$at+36
        [Array]::Copy($Old,$other,$new,$at,36)
        $generation=[Math]::Max((Read-BE32 $Old ($at+12)),(Read-BE32 $Old ($other+12)))+1
        Write-BE32 $new ($at+12) $generation
        if ($i -eq 2) {Write-BE32 $new ($at+16) $RootAdler;Write-BE32 $new ($at+20) 31457280}
        Write-BE32 $new $at (Get-Adler $new ($at+4) 32)
        Log ("Bank 1 record {0}: generation={1}, image Adler={2:x8}, size={3}" -f $i,$generation,(Read-BE32 $new ($at+16)),(Read-BE32 $new ($at+20)))
    }
    # Independently check that no active-bank or unrelated bytes changed.
    for($i=0;$i -lt 360;$i++) {
        $rec=[int][Math]::Floor($i/36)
        if ($rec -notin @(0,2,4) -and $Old[$i] -ne $new[$i]) {throw 'Unexpected change to shared/active data.'}
    }
    foreach($i in @(0,2,4)) {if ((Read-BE32 $new (36*$i)) -ne (Get-Adler $new (36*$i+4) 32)) {throw 'New metadata checksum failed.'}}
    return ,$new
}
function Remove-OwnTemp {
    if (-not $script:TempDir -or $script:TempDir -notmatch '^/tmp/g1-activate-[a-f0-9]{32}$') {return}
    Assert-TargetMac
    Assert-RemoteMac
    $null=Shell-OK ("rm -f $script:TempDir/helper $script:TempDir/current.bin $script:TempDir/pending.bin; rmdir $script:TempDir") 20
    $script:TempDir=$null
}
try {
    Log 'G1 Bank 1 metadata activation V2. NO firmware re-upload, NO backup.'
    Log 'Only exact target, exact known partitions, and three verified image records are permitted.'
    Init-TargetLock
    Wait-Shell 150
    $bank=Get-Bank
    if ($bank -eq 1) {Log 'Bank 1 is already active. Nothing to write.';exit 0}
    Assert-InactiveBank1
    Assert-NoFlashWriter
    foreach($dev in @('mtd8','mtd9','mtd12','mtd13')) {
        $expected=if($dev -in @('mtd8','mtd9')) {$KernelHash} else {$TkHash}
        if ((Get-RemoteHash ('/dev/'+$dev)) -cne $expected) {throw "Partition mismatch: $dev"}
    }
    Log 'Both original kernel/TK pairs verified.'
    Select-Bank1Ubi
    $v=Ensure-Bank1Node
    Assert-Bank1Node $v
    if ((Get-RemoteHash $v) -cne $LogicalHash) {throw 'Staged Bank 1 rootfs no longer matches the previously verified image.'}
    Log 'New rootfs matches. No need to install or upload again.'
    Log 'Removing temporary UBI node.'
    Remove-OwnUbiNode
    Log 'Detaching temporary inactive UBI attachment if created by this run.'
    Detach-OwnUbi
    Log 'Inactive UBI cleanup completed.'
    $helper=New-Helper
    Log 'Reading native boot metadata (read-only).'
    [byte[]]$old=Read-Metadata $helper
    Assert-OldMetadata $old
    Log 'Native metadata read confirms three missing image headers; original Bank 2 headers valid.'
    $r=Shell-OK ("$helper hash /dev/mtd10") 180
    $m=[regex]::Match($r,'(?im)^ADLER=([a-f0-9]{8})\s*$')
    if (-not $m.Success) {throw 'Could not compute complete inactive rootfs checksum.'}
    [long]$adler=[Convert]::ToInt64($m.Groups[1].Value,16)
    [byte[]]$new=Make-NewMetadata $old $adler
    $pending=$script:TempDir+'/pending.bin'
    $b64=[Convert]::ToBase64String($new)
    $null=Shell-OK ("printf %s '$b64' | base64 -d > $pending") 20
    $pendingHash=Get-ByteHash $new
    if ((Get-RemoteHash $pending) -cne $pendingHash) {throw 'Pending metadata transfer hash mismatch.'}
    Log 'Ready. This writes shared boot metadata with the vendor nv_write API.'
    Log 'WARNING: Unofficial image may fail to boot. If the device does not start, UART recovery may be required.'
    Log 'No automatic backup. Bank 2 image and other metadata record bytes are preserved in the proposed update; shared metadata is still being written.'
    $answer=Read-Host 'Type ACTIVATE to accept this risk and register Bank 1, or press Enter to cancel'
    if ($answer -cne 'ACTIVATE') {Log 'Cancelled before metadata write.';exit 2}
    Assert-InactiveBank1
    Assert-NoFlashWriter
    [byte[]]$current=Read-Metadata $helper
    if ((Get-ByteHash $current) -cne (Get-ByteHash $old)) {throw 'Metadata changed since it was read; no write.'}
    if ((Get-RemoteHash $pending) -cne $pendingHash) {throw 'Pending metadata changed; no write.'}
    Assert-TargetMac
    Assert-RemoteMac
    $script:WriteAttempted=$true
    $null=Shell-OK ("$helper write $pending") 120
    [byte[]]$after=Read-Metadata $helper
    if ((Get-ByteHash $after) -cne $pendingHash) {throw 'Shared metadata read-back mismatch. DO NOT reboot or retry blindly.'}
    $script:WriteVerified=$true
    Log 'Bank 1 boot records written and verified through native API.'
    $null=Shell-OK 'sync' 30
    Remove-OwnTemp
    Log 'Rebooting only the identified target modem. Waiting up to 5 minutes for Telnet.'
    Assert-TargetMac
    Assert-RemoteMac
    try {Send-Text 'reboot'} catch {Log 'Reboot command connection ended.'}
    Close-Shell
    Start-Sleep -Seconds 20
    Wait-Shell 300
    $newBank=Get-Bank
    if ($newBank -ne 1) {throw 'Bank 1 is still not active. Do not repeat this procedure blindly.'}
    Log 'SUCCESS: Bank 1 is active. Verify modem service in the UI.'
    exit 0
} catch {
    Log ('STOP: '+$_.Exception.Message)
    if ($script:WriteVerified) {Log 'Metadata write was verified, but successful boot was NOT confirmed.'}
    elseif ($script:WriteAttempted) {Log 'Metadata write attempted; outcome uncertain. Do not restart or retry blindly.'}
    else {Log 'No boot-metadata write was attempted.'}
    exit 1
} finally {
    if ($null -ne $script:Stream -and -not $script:WriteAttempted) {
        if ($script:CreatedUbiNode) {try {Remove-OwnUbiNode} catch {Log 'Temporary UBI node cleanup not confirmed.'}}
        if ($script:Attached) {try {Detach-OwnUbi} catch {Log 'Temporary UBI attachment cleanup not confirmed.'}}
        if ($script:TempDir) {try {Remove-OwnTemp} catch {Log 'Temporary RAM directory cleanup not confirmed.'}}
    }
    Close-Shell
    Log "Log: $RunDir"
}
