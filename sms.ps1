# Tests dot-source this file for its functions: no config.json and no main loop then.
$dotSourced = $MyInvocation.InvocationName -eq '.'

# Load configuration from config.json
$configPath = Join-Path $PSScriptRoot "config.json"
if (-not $dotSourced) {
    if (-not (Test-Path $configPath)) {
        Write-Host "ERROR: config.json not found at $configPath"
        exit 1
    }
    $config = Get-Content $configPath -Raw | ConvertFrom-Json
}

$email		= $config.email
$mail_srv	= $config.mail_srv
$mail_port	= $config.mail_port
$login		= $config.login
$pass		= $config.pass

$modemFriendlyName = $config.modemFriendlyName

$tg_token	= $config.telegram_bot_token
$tg_chat_id	= $config.telegram_chat_id

# File paths
$logPath = Join-Path $PSScriptRoot "\log\_sms_log.txt"
$checkPath = Join-Path $PSScriptRoot "\check\_sms_work.txt"
$archivePath = Join-Path $PSScriptRoot "\archive\_sms_archive.txt"
$pendingPath = Join-Path $PSScriptRoot "\check\parts.json"

# Phone number to name mapping
$phoneBook = @{
    # Alphanumeric senders (7-bit GSM decoded)
    "A-Business" = "Alfa-Bank"
    "T-Bank" = "T-Bank"
    "ETBANK.RU" = "IP-Business"
    # Legacy keys (nibble-swapped, for fallback)
    "1C690BE3F4BBBC393" = "Alfa-Bank"
    "54AA038EC5AB4A55" = "IP-Business"
    "4D6903CEE530" = "T-Bank"
    # Numeric senders
    "900" = "Sberbank"
    "77677283" = "MCHS"
    "778467" = "MTS"


}

# Global variables for state management
$Script:PendingMessages = @{}
$Script:MaxWaitTime = 300  # Maximum wait time for parts (5 minutes)
# PDU hash -> when it was archived. A PDU still on the SIM because AT+CMGD did not go
# through is re-read on the next pass: it is deleted again, not archived and sent twice.
$Script:ProcessedPdus = @{}
$Script:PduMemoryHours = 168  # a week: far longer than any modem outage before a retry
# PDU hash -> failed parses. An SMS that did not parse stays on the SIM to be read again.
$Script:ParseFailures = @{}
$Script:MaxParseAttempts = 3

function Get-ModemPort {
    # Search modem by friendly name, then by USB VID. Only "(COMn)" in a device name is a port:
    # the VID search also finds the modem's mass-storage and modem-class devices, and their
    # names taken for a port (Jul, Oct 2026) reset the missing count the USB self-healing needs.
    foreach ($search in { Get-PnpDevice -Status OK -FriendlyName $modemFriendlyName -ErrorAction SilentlyContinue },
                        { Get-PnpDevice -Status OK | Where-Object { $_.InstanceId -like "USB\VID_12D1*" } }) {
        foreach ($d in & $search) {
            if ($d.Name -match '\((COM\d+)\)') { return $Matches[1] }
        }
    }
    return $null
}

function Update-CheckFile {
    # Write a fresh UTC timestamp so Check_SMS can verify freshness instead of merely
    # testing for existence. Called only after the modem answers AT+CMGL.
    try {
        Set-Content -Path $checkPath -Value ([DateTime]::UtcNow.ToString('o')) -Encoding ASCII -Force
    } catch {
        Write-Host "Warning: Could not update check file: $_"
    }
}

function Write-LogFile {
    param([string]$content)
    try {
        Add-Content -Path $logPath -Value $content -Encoding UTF8
    } catch {
        Write-Host "Warning: Could not write to log file: $_"
    }
}

# ── HTML archive helpers ──────────────────────────────────────────────────────

function Format-Bal {
    param([double]$v)
    return ($v.ToString('N2', [System.Globalization.CultureInfo]::InvariantCulture) `
            -replace ',', [char]0x2009)   # thin space as thousand separator
}

function Get-LastHtmlBalance {
    param([string]$html)
    $m = [regex]::new(
        '<td class="num">(-?[\d\u2009 ]+\.\d{2})</td>',
        [System.Text.RegularExpressions.RegexOptions]::RightToLeft
    ).Match($html)
    if (-not $m.Success) { return $null }
    return [double]($m.Groups[1].Value -replace '[\u2009 ]', '')
}

function New-UnknownRow {
    param([string]$dt, [double]$diff, [double]$bal)
    $inv  = [System.Globalization.CultureInfo]::InvariantCulture
    $sign = if ($diff -gt 0) { "+$($diff.ToString('0.00', $inv))" } `
            else              { $diff.ToString('0.00', $inv) }
    $iStr = if ($diff -gt 0) { Format-Bal $diff    } else { '' }
    $eStr = if ($diff -lt 0) { Format-Bal (-$diff) } else { '' }
    return "      <tr class=`"unknown`"><td>$dt</td><td class=`"num income`">$iStr</td><td class=`"num expense`">$eStr</td><td class=`"num`">$(Format-Bal $bal)</td><td>&#x26A0; Неизвестная операция ($sign)</td></tr>"
}

function New-HtmlRow {
    param([string]$css, [string]$dt, [double]$bal,
          [double]$inc, [double]$exp, [string]$comment)
    $iStr = if ($inc -gt 0) { Format-Bal $inc } else { '' }
    $eStr = if ($exp -gt 0) { Format-Bal $exp } else { '' }
    return "      <tr class=`"$css`"><td>$dt</td><td class=`"num income`">$iStr</td><td class=`"num expense`">$eStr</td><td class=`"num`">$(Format-Bal $bal)</td><td>$comment</td></tr>"
}

function Update-HtmlArchive {
    param([hashtable]$message)

    $sender = $message.PhoneName
    $text   = $message.Text.Trim()
    $dt     = "$($message.Date) $($message.Time)"

    $htmlFiles = @{
        'Alfa-Bank'    = Join-Path $PSScriptRoot 'archive\alfa_bank_archive.html'
        'Sberbank'     = Join-Path $PSScriptRoot 'archive\sberbank_archive.html'
        'IP-Business' = Join-Path $PSScriptRoot 'archive\ip_business_archive.html'
        'T-Bank'       = Join-Path $PSScriptRoot 'archive\tbank_archive.html'
    }
    if (-not $htmlFiles.ContainsKey($sender)) { return }
    $htmlPath = $htmlFiles[$sender]
    if (-not (Test-Path $htmlPath)) { return }

    $html         = [System.IO.File]::ReadAllText($htmlPath, [System.Text.Encoding]::UTF8)
    $lastBal      = Get-LastHtmlBalance $html
    $newRows      = [System.Collections.Generic.List[string]]::new()
    $txDelta      = 0
    $unknownDelta = 0

    # ── Alfa-Bank ─────────────────────────────────────────────────────────────
    if ($sender -eq 'Alfa-Bank') {
        $txType = $null; $amount = 0.0; $reportedBal = 0.0; $comment = ''

        if ($text -match '(?i)Postupilo\s+([\d.]+)\s+schet\s+\*\d+\s+ot\s+(.*?)\s+schet\s+\*\d+\.\s+Ostatok\s+([\d.]+)') {
            $txType = 'credit'; $amount = [double]$Matches[1]
            $comment = "Поступление от $($Matches[2].Trim())"
            $reportedBal = [double]$Matches[3]
        } elseif ($text -match '(?i)Spisano\s+([\d.]+)\s+schet\s+\*\d+.*?v\s+adres\s+(.*?)\s+schet\s+\*\d+\.\s+Ostatok\s+([\d.]+)') {
            $txType = 'debit'; $amount = [double]$Matches[1]
            $comment = "Списание: $($Matches[2].Trim())"
            $reportedBal = [double]$Matches[3]
        }

        if ($txType) {
            if ($null -ne $lastBal) {
                # Balance right before THIS transaction, derived from the bank-reported post-balance.
                $preActual = if ($txType -eq 'credit') { $reportedBal - $amount } else { $reportedBal + $amount }
                $gap = $preActual - $lastBal
                if ([Math]::Abs($gap) -gt 0.015) {
                    # Unknown activity since our last known balance; reconcile up to pre-tx actual.
                    $newRows.Add((New-UnknownRow $dt $gap $preActual))
                    $unknownDelta++
                }
            }
            # Operation row always ends at the bank-reported balance (avoids double-applying the amount).
            $newBal = $reportedBal
            $inc = if ($txType -eq 'credit') { $amount } else { 0.0 }
            $xp  = if ($txType -eq 'debit')  { $amount } else { 0.0 }
            $newRows.Add((New-HtmlRow $txType $dt $newBal $inc $xp $comment))
            $txDelta = 1
        }
    }

    # ── Sberbank ──────────────────────────────────────────────────────────────
    elseif ($sender -eq 'Sberbank') {
        $txType = $null; $amount = 0.0; $reportedBal = 0.0; $comment = ''
        $ap = '(\d[\d\xA0 ]*(?:[.,]\d+)?)'         # amount sub-pattern, kopecks included
        $bp = 'Баланс:?\s*([\d\xA0 ]+[.,]?\d*)'   # balance sub-pattern

        if      ($text -match "(?i)Зачисление\s+$ap\S+\s+$bp")      { $txType='credit'; $comment='Зачисление' }
        elseif  ($text -match "(?i)Перевод\s+$ap\S+.*?$bp")         { $txType='credit'; $comment='Перевод (входящий)' }
        elseif  ($text -match "(?i)Выдача\s+$ap\S+.*?$bp")          { $txType='debit';  $comment='Выдача в банкомате' }
        elseif  ($text -match "(?i)Списание\s+$ap\S+\s+$bp")        { $txType='debit';  $comment='Списание' }
        elseif  ($text -match "(?i)плата\s+\S+\s+$ap\S+.*?$bp")     { $txType='debit';  $comment='Плата за уведомления' }

        if ($txType) {
            # [double]'1234,56' silently gives 123456 (comma = thousands separator), so normalize first.
            $amount      = [double]($Matches[1] -replace '[\xA0 ]', '' -replace ',', '.')
            $reportedBal = [double]($Matches[2] -replace '[\xA0 ]', '' -replace ',', '.')
            if ($null -ne $lastBal) {
                # Balance right before THIS transaction, derived from the bank-reported post-balance.
                $preActual = if ($txType -eq 'credit') { $reportedBal - $amount } else { $reportedBal + $amount }
                $gap = $preActual - $lastBal
                if ([Math]::Abs($gap) -gt 0.015) {
                    # Unknown activity since our last known balance; reconcile up to pre-tx actual.
                    $newRows.Add((New-UnknownRow $dt $gap $preActual))
                    $unknownDelta++
                }
            }
            # Operation row always ends at the bank-reported balance (avoids double-applying the amount).
            $newBal = $reportedBal
            $inc = if ($txType -eq 'credit') { $amount } else { 0.0 }
            $xp  = if ($txType -eq 'debit')  { $amount } else { 0.0 }
            $newRows.Add((New-HtmlRow $txType $dt $newBal $inc $xp $comment))
            $txDelta = 1
        }
    }

    # ── IP-Business ──────────────────────────────────────────────────────────
    elseif ($sender -eq 'IP-Business') {
        if ($text -match '(?i)Остаток\s+([\d.]+)\s+RUB') {
            # Balance snapshot
            $snapBal = [double]$Matches[1]
            if ($null -ne $lastBal) {
                $diff = $snapBal - $lastBal
                if ([Math]::Abs($diff) -gt 0.015) {
                    $newRows.Add((New-UnknownRow $dt $diff $snapBal))
                    $unknownDelta++
                }
            }
            $newRows.Add("      <tr class=`"snapshot`"><td>$dt</td><td class=`"num income`"></td><td class=`"num expense`"></td><td class=`"num`">$(Format-Bal $snapBal)</td><td>&#x2713; Сверка баланса</td></tr>")
        } elseif ($text -match '(?i)(Зачисление|Списание)\s+([\d.]+)\s+RUB\.\s+Контрагент\s+(.*?)\.?\s*$') {
            # Save groups BEFORE any other -match (which would overwrite $Matches).
            $opName, $amountStr, $cpRaw = $Matches[1], $Matches[2], $Matches[3]
            $txType  = if ($opName -like 'З*' -or $opName -like 'з*') { 'credit' } else { 'debit' }
            $amount  = [double]$amountStr
            $cp      = $cpRaw.Trim() -replace '\.$', ''
            $comment = if ($txType -eq 'credit') { "Поступление от $cp" } else { "Списание: $cp" }
            $newBal  = if ($null -ne $lastBal) {
                if ($txType -eq 'credit') { $lastBal + $amount } else { $lastBal - $amount }
            } else { $amount }
            $inc = if ($txType -eq 'credit') { $amount } else { 0.0 }
            $xp  = if ($txType -eq 'debit')  { $amount } else { 0.0 }
            $newRows.Add((New-HtmlRow $txType $dt $newBal $inc $xp $comment))
            $txDelta = 1
        }
    }

    # ── T-Bank ────────────────────────────────────────────────────────────────
    # Working account of the managers, not a client-facing one: top-ups from other
    # accounts and ATM withdrawals. There is no counterparty field in these SMS —
    # "Др. банк" and "Банкомат Т-Банка" name the channel, not the payer.
    elseif ($sender -eq 'T-Bank') {
        $txType = $null; $amount = 0.0; $reportedBal = 0.0; $comment = ''
        # Amount and balance arrive both as "RUB" and as "₽" (wording changed in Mar 2026).
        $cur = '(?:RUB|₽)'
        $num = '([\d  .,]+?)'

        if ($text -match "(?i)Пополнение\.\s*Сч[её]т\s+\S+\.\s*$num\s*$cur\..*?Доступно\s+$num\s*$cur\s*$") {
            $txType = 'credit'; $comment = 'Пополнение (перевод с другого счёта)'
            $amount      = [double]($Matches[1] -replace '[  ]', '' -replace ',', '.')
            $reportedBal = [double]($Matches[2] -replace '[  ]', '' -replace ',', '.')
        } elseif ($text -match "(?i)Снятие,\s*(?:сч[её]т\s+карты|карт[аы])\s*\*?(\d+)\.\s*$num\s*$cur\..*?Доступно\s+$num\s*$cur\s*$") {
            $txType = 'debit'; $comment = "Снятие наличных, карта *$($Matches[1])"
            $amount      = [double]($Matches[2] -replace '[  ]', '' -replace ',', '.')
            $reportedBal = [double]($Matches[3] -replace '[  ]', '' -replace ',', '.')
        }

        if ($txType) {
            if ($null -ne $lastBal) {
                # Balance right before THIS transaction, derived from the bank-reported post-balance.
                $preActual = if ($txType -eq 'credit') { $reportedBal - $amount } else { $reportedBal + $amount }
                $gap = $preActual - $lastBal
                if ([Math]::Abs($gap) -gt 0.015) {
                    # Unknown activity since our last known balance; reconcile up to pre-tx actual.
                    $newRows.Add((New-UnknownRow $dt $gap $preActual))
                    $unknownDelta++
                }
            }
            # Operation row always ends at the bank-reported balance (avoids double-applying the amount).
            $newBal = $reportedBal
            $inc = if ($txType -eq 'credit') { $amount } else { 0.0 }
            $xp  = if ($txType -eq 'debit')  { $amount } else { 0.0 }
            $newRows.Add((New-HtmlRow $txType $dt $newBal $inc $xp $comment))
            $txDelta = 1
        }
    }

    if ($newRows.Count -eq 0) { return }

    # Insert rows before </tbody>
    $pos = $html.LastIndexOf('</tbody>')
    if ($pos -lt 0) { return }
    $html = $html.Substring(0, $pos) + ($newRows -join "`n") + "`n    " + $html.Substring($pos)

    # Update footer counters
    if ($txDelta -gt 0) {
        $m = [regex]::Match($html, 'Операций:\s*(\d+)')
        if ($m.Success) { $html = $html.Replace($m.Value, "Операций: $([int]$m.Groups[1].Value + $txDelta)") }
    }
    if ($unknownDelta -gt 0) {
        $m = [regex]::Match($html, 'Неизвестных:\s*(\d+)')
        if ($m.Success) { $html = $html.Replace($m.Value, "Неизвестных: $([int]$m.Groups[1].Value + $unknownDelta)") }
    }

    [System.IO.File]::WriteAllText($htmlPath, $html, [System.Text.Encoding]::UTF8)
}

function Write-ArchiveFile {
    param([hashtable]$message)
    try {
        if ($message.IsIncomplete) {
            $archiveLine = "`"$($message.Date) $($message.Time)`"`t`"$($message.PhoneName) (INCOMPLETE: $($message.ReceivedParts.Count)/$($message.TotalParts))`"`t`"$($message.Text)`""
        } else {
            $archiveLine = "`"$($message.Date) $($message.Time)`"`t`"$($message.PhoneName)`"`t`"$($message.Text)`""
        }
        Add-Content -Path $archivePath -Value $archiveLine -Encoding UTF8
    } catch {
        Write-Host "Warning: Could not write to archive file: $_"
    }
    if (-not $message.IsIncomplete) {
        try {
            Update-HtmlArchive -message $message
        } catch {
            $errMsg = "Warning: Could not update HTML archives for $($message.PhoneName) '$($message.Text.Substring(0, [Math]::Min(60, $message.Text.Length)))': $_"
            Write-Host $errMsg
            Write-LogFile "[$(Get-Date -Format 'u')] $errMsg"
        }
    }
}

function HexToBytes {
    param([string]$hex)
    $bytes = [byte[]]::new($hex.Length / 2)
    for ($i = 0; $i -lt $hex.Length; $i += 2) {
        $bytes[$i / 2] = [Convert]::ToByte($hex.Substring($i, 2), 16)
    }
    return $bytes
}

function Parse-PDU-Message {
    param([string]$pdu, [int]$index)
    try {
        $pduBytes = HexToBytes $pdu
        
        # SMSC length
        $smscLen = $pduBytes[0]
        $pos = 1 + $smscLen  # Skip SMSC
        if ($pos -ge $pduBytes.Length) {
            Write-Host "Invalid PDU: too short after SMSC"
            return $null
        }
        
        # First octet
        $firstOctet = $pduBytes[$pos]
        $pos++
        $hasUdh = ($firstOctet -band 0x40) -ne 0
        
        # Sender address length
        $senderLen = $pduBytes[$pos]
        $pos++
        
        # Sender type
        $senderType = $pduBytes[$pos]
        $pos++
        
        # Determine whether sender is alphanumeric
        $isAlphanumeric = ($senderType -band 0xF0) -in 0xD0, 0xD1
        
        # Parse sender
        if ($isAlphanumeric) {
            # Alphanumeric: senderLen is in semi-octets, bytes = ceil(senderLen/2)
            # Number of 7-bit characters = floor(senderLen * 4 / 7)
            $senderBytesCount = [Math]::Ceiling($senderLen / 2)
            $senderChars = [Math]::Floor($senderLen * 4 / 7)
            if ($pos + $senderBytesCount -gt $pduBytes.Length) {
                Write-Host "Invalid PDU: sender data exceeds length"
                return $null
            }
            $senderBytes = $pduBytes[$pos..($pos + $senderBytesCount - 1)]
            $sender = Decode-7BitGSM $senderBytes $senderChars
            $sender = $sender -replace '[\x00-\x1F\x7F-\x9F]', ''
            $pos += $senderBytesCount
        } else {
            # Numeric: swapped nibbles
            $senderBytesCount = [Math]::Ceiling($senderLen / 2)
            if ($pos + $senderBytesCount -gt $pduBytes.Length) {
                Write-Host "Invalid PDU: sender data exceeds length"
                return $null
            }
            
            $senderBytes = $pduBytes[$pos..($pos + $senderBytesCount - 1)]
            $sender = ""
            foreach ($b in $senderBytes) {
                $low = $b -band 0x0F
                $high = ($b -shr 4) -band 0x0F
                $sender += $low.ToString('X')
                if ($high -ne 0xF) { $sender += $high.ToString('X') }
            }
            
            # Add + for international format
            if ($senderType -eq 0x91 -and $sender -match "^\d") {
                $sender = "+$sender"
            }
            $pos += $senderBytesCount
        }
        
        # TP-PID
        $tpPid = $pduBytes[$pos]
        $pos++
        
        # TP-DCS
        $dcs = $pduBytes[$pos]
        $pos++
        $isUcs2 = ($dcs -band 0x0C) -eq 0x08
        $is8Bit = ($dcs -band 0x0C) -eq 0x04
        $is7Bit = -not ($isUcs2 -or $is8Bit)
        
        # TP-SCTS (7 bytes) - Timestamp
        if ($pos + 7 -gt $pduBytes.Length) {
            Write-Host "Invalid PDU: timestamp exceeds length"
            return $null
        }
        
        $scts = $pduBytes[$pos..($pos + 6)]
        $year = "{0:X}{1:X}" -f ($scts[0] -band 0x0F), ($scts[0] -shr 4)
        $month = "{0:X}{1:X}" -f ($scts[1] -band 0x0F), ($scts[1] -shr 4)
        $day = "{0:X}{1:X}" -f ($scts[2] -band 0x0F), ($scts[2] -shr 4)
        $hour = "{0:X}{1:X}" -f ($scts[3] -band 0x0F), ($scts[3] -shr 4)
        $minute = "{0:X}{1:X}" -f ($scts[4] -band 0x0F), ($scts[4] -shr 4)
        $second = "{0:X}{1:X}" -f ($scts[5] -band 0x0F), ($scts[5] -shr 4)
        
        $date = "20$year.$month.$day"
        $time = $hour + ":" + $minute + ":" + $second
        $pos += 7
        
        # TP-UDL (User Data Length)
        if ($pos -ge $pduBytes.Length) {
            Write-Host "Invalid PDU: UDL exceeds length"
            return $null
        }
        
        $udl = $pduBytes[$pos]
        $pos++

        # For 7-bit encoding, UDL is in septets (characters); for UCS2/8-bit, it's in octets
        if ($is7Bit) {
            $udlBytes = [Math]::Ceiling($udl * 7 / 8)
        } else {
            $udlBytes = $udl
        }

        # User Data
        $remainingBytes = $pduBytes.Length - $pos
        if ($remainingBytes -lt $udlBytes) {
            Write-Host "Warning: UD requires $udlBytes bytes but only $remainingBytes remain"
            $udlBytes = $remainingBytes
            if ($is7Bit) {
                $udl = [Math]::Floor($udlBytes * 8 / 7)
            } else {
                $udl = $udlBytes
            }
        }

        $ud = $pduBytes[$pos..($pos + $udlBytes - 1)]

        # Parse UDH
        $udhLen = 0
        $multipartInfo = $null
        $textSeptets = $udl
        $bitOffset = 0

        if ($hasUdh -and $ud.Length -gt 0) {
            $udhLen = $ud[0]
            if ($udhLen -gt 0 -and $ud.Length -ge $udhLen + 1) {
                $udhData = $ud[1..$udhLen]
                $i = 0
                while ($i -lt $udhData.Length) {
                    $iei = $udhData[$i++]
                    if ($i -ge $udhData.Length) { break }
                    $iedLen = $udhData[$i++]
                    if ($i + $iedLen -gt $udhData.Length) { break }
                    $ied = $udhData[$i..($i + $iedLen - 1)]

                    if ($iei -eq 0x00 -and $iedLen -eq 3) {
                        $multipartInfo = @{ Ref = $ied[0]; Total = $ied[1]; Part = $ied[2]; Type = "8bit" }
                        break
                    } elseif ($iei -eq 0x08 -and $iedLen -eq 4) {
                        $ref = ($ied[0] -shl 8) -bor $ied[1]
                        $multipartInfo = @{ Ref = $ref; Total = $ied[2]; Part = $ied[3]; Type = "16bit" }
                        break
                    }
                    $i += $iedLen
                }
            }

            if ($is7Bit) {
                # For 7-bit: UDH occupies ceil((udhLen+1)*8/7) septets, with fill bits for alignment
                $udhBits = ($udhLen + 1) * 8
                $udhSeptets = [Math]::Ceiling($udhBits / 7)
                $textSeptets = $udl - $udhSeptets
                $bitOffset = $udhSeptets * 7
                # Keep all bytes — decoder will use bit offset to skip UDH
            } else {
                # For UCS2/8-bit: just strip UDH bytes
                $ud = $ud[($udhLen + 1)..($ud.Length - 1)]
            }
        }

        # Decode User Data based on DCS
        $decodedText = ""
        if ($isUcs2) {
            $decodedText = [Text.Encoding]::BigEndianUnicode.GetString($ud)
        } elseif ($is7Bit) {
            $decodedText = Decode-7BitGSM $ud $textSeptets $bitOffset
        } elseif ($is8Bit) {
            $decodedText = [Text.Encoding]::ASCII.GetString($ud)
        } else {
            Write-Host "Unsupported DCS encoding"
            return $null
        }
        $decodedText = $decodedText -replace '[\x00-\x1F\x7F-\x9F]', ''
        
        # Phone name mapping
        $phoneName = $sender
        if ($phoneBook.ContainsKey($sender)) {
            $phoneName = $phoneBook[$sender]
        }
        
        $message = @{
            Index = $index
            Phone = $sender
            PhoneName = $phoneName
            Date = $date
            Time = $time
            Text = $decodedText.Trim()
            Raw = $pdu
            Timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            DateTime = $null
        }
        
        # Setting the DateTime from fallback to the current date in case of an error
        try {
            $message.DateTime = [datetime]::ParseExact("$date $time", "yyyy.MM.dd HH:mm:ss", $null)
        } catch {
            Write-Host "Invalid timestamp in PDU, using current time: $_"
            $message.DateTime = Get-Date
            $message.Date = (Get-Date).ToString("yyyy.MM.dd")
            $message.Time = (Get-Date).ToString("HH:mm:ss")
        }
        
        $message.IsMultipart = $multipartInfo -ne $null
        $message.MultipartInfo = $multipartInfo
        return $message
    } catch {
        # Logged, not just printed: the console of the scheduled task is seen by no one.
        Write-Host "Error parsing PDU: $_"
        Write-LogFile "[$(Get-Date -Format 'u')] PDU PARSE ERROR index $index : $_"
        return $null
    }
}

function Decode-7BitGSM {
    param([byte[]]$data, [int]$udl, [int]$bitOffset = 0)

    # GSM 03.38 default alphabet indexed by septet value; 0x1B escapes into the extension
    # table. It is not ASCII: '@' is 0x00, '$' 0x02, '_' 0x11, and '[' exists only escaped.
    $alphabet  = '@£$¥èéùìòÇ' + "`n" + 'Øø' + "`r" + 'ÅåΔ_ΦΓΛΩΠΨΣΘΞ' + [char]0x1B +
                 'ÆæßÉ !"#¤%&''()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà'
    $extension = @{ 0x0A = "`f"; 0x14 = '^'; 0x28 = '{'; 0x29 = '}'; 0x2F = '\'
                    0x3C = '['; 0x3D = '~'; 0x3E = ']'; 0x40 = '|'; 0x65 = '€' }

    # 7-bit unpacking with optional bit offset (for skipping UDH in multipart)
    $bits = New-Object System.Collections.BitArray -ArgumentList (,$data)
    $septets = [System.Collections.Generic.List[int]]::new()
    for ($i = 0; $i -lt $udl; $i++) {
        $charBits = 0
        for ($j = 0; $j -lt 7; $j++) {
            $bitIndex = $bitOffset + ($i * 7) + $j
            if ($bitIndex -lt $bits.Length -and $bits[$bitIndex]) {
                $charBits = $charBits -bor (1 -shl $j)
            }
        }
        $septets.Add($charBits)
    }
    # Trailing zero septets are fill bits (an address length counted in whole octets),
    # not '@': trimmed as before, when they decoded to NUL.
    while ($septets.Count -gt 0 -and $septets[$septets.Count - 1] -eq 0) {
        $septets.RemoveAt($septets.Count - 1)
    }

    $text = [System.Text.StringBuilder]::new()
    for ($i = 0; $i -lt $septets.Count; $i++) {
        if ($septets[$i] -ne 0x1B) {
            [void]$text.Append($alphabet[$septets[$i]])
        } elseif ($i + 1 -lt $septets.Count) {
            $i++
            # An unknown extension code reads as its default-alphabet character (GSM 03.38).
            if ($extension.ContainsKey($septets[$i])) { [void]$text.Append($extension[$septets[$i]]) }
            else { [void]$text.Append($alphabet[$septets[$i]]) }
        }
    }
    return $text.ToString()
}

function Process-MultipartMessage {
    param([hashtable]$message)
    
    $multipart = $message.MultipartInfo
    $messageId = "$($message.Phone)_$($multipart.Ref)"

    # A part arriving after its message was flushed as incomplete starts a new pending entry
    # and goes out as a fragment: skipping it lost the parts that came 8-12 min late (Aug 2026).
    if (-not $Script:PendingMessages.ContainsKey($messageId)) {
        $Script:PendingMessages[$messageId] = @{
            Phone = $message.Phone
            PhoneName = $message.PhoneName
            Date = $message.Date
            Time = $message.Time
            TotalParts = $multipart.Total
            ReceivedParts = @{}
            OriginalIndices = @()
            Timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }
    }
    
    $pending = $Script:PendingMessages[$messageId]
    
    # Bring the part number to the line
    $partKey = $multipart.Part.ToString()

    # Check for duplicate part
    if ($pending.ReceivedParts.ContainsKey($partKey)) { return $null }
    
    # Add part
    $pending.ReceivedParts[$partKey] = $message.Text
    $pending.OriginalIndices += $message.Index
    $pending.LastUpdated = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    
    Write-Host "Multipart progress: $messageId - $($pending.ReceivedParts.Count)/$($pending.TotalParts) parts"
    
    # Check if complete
    if ($pending.ReceivedParts.Count -eq $pending.TotalParts) {
        # Sort parts and merge
        $sortedParts = $pending.ReceivedParts.Keys | Sort-Object { [int]$_ }
        $fullText = ($sortedParts | ForEach-Object { $pending.ReceivedParts[$_] }) -join ""
        $completedMsg = @{
            Phone = $pending.Phone
            PhoneName = $pending.PhoneName
            Date = $pending.Date
            Time = $pending.Time
            Text = $fullText.Trim()
            IsMerged = $true
            OriginalIndices = $pending.OriginalIndices
            IsIncomplete = $false
        }
        # Remove from pending
        $Script:PendingMessages.Remove($messageId)
        return $completedMsg
    }
    return $null  # Not complete yet
}

function Process-SingleMessage {
    param([hashtable]$message)
    return @{
        Phone = $message.Phone
        PhoneName = $message.PhoneName
        Date = $message.Date
        Time = $message.Time
        Text = $message.Text
        IsMerged = $false
        OriginalIndices = @($message.Index)
        IsIncomplete = $false
    }
}

function Process-IncompleteMultipart {
    # The state changes below reach parts.json through Save-Parts in the main loop, which runs
    # before any notification: a crash in between replays this flush from parts.json on restart,
    # it cannot send twice (the parts themselves left the SIM in earlier iterations). Saving here
    # instead would persist the removal before the message is archived and could lose it.
    [System.Collections.ArrayList]$incomplete = @()
    $currentTime = Get-Date
    
    foreach ($messageId in @($Script:PendingMessages.Keys)) {
        $pending = $Script:PendingMessages[$messageId]
        $timeDiff = ($currentTime - [datetime]::ParseExact($pending.Timestamp, "yyyy-MM-dd HH:mm:ss", $null)).TotalSeconds
        
        if ($timeDiff -ge $Script:MaxWaitTime) {
            # Sort and merge available parts, mark missing
            $sortedParts = $pending.ReceivedParts.Keys | Sort-Object { [int]$_ }
            $fullText = ""
            for ($p = 1; $p -le $pending.TotalParts; $p++) {
                $pKey = $p.ToString()
                if ($pending.ReceivedParts.ContainsKey($pKey)) {
                    $fullText += $pending.ReceivedParts[$pKey]
                } else {
                    $fullText += "[MISSING PART $p]"
                }
            }
            
            $incompleteMsg = @{
                Phone = $pending.Phone
                PhoneName = $pending.PhoneName
                Date = $pending.Date
                Time = $pending.Time
                Text = $fullText.Trim() + " [INCOMPLETE: $($pending.ReceivedParts.Count)/$($pending.TotalParts) parts]"
                IsMerged = $true
                OriginalIndices = $pending.OriginalIndices
                IsIncomplete = $true
                ReceivedParts = $pending.ReceivedParts  # for the "(INCOMPLETE: k/n)" archive label
                TotalParts = $pending.TotalParts
            }

            $incomplete.Add($incompleteMsg) | Out-Null

            # Remove from pending
            $Script:PendingMessages.Remove($messageId)
        }
    }
    return ,$incomplete
}

function Get-PduKey {
    param([string]$pdu)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try {
        return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($pdu))) -replace '-', ''
    } finally {
        $sha.Dispose()
    }
}

function Test-ParseGiveUp {
    # Counts a failed parse of the PDU; true on the MaxParseAttempts-th one, when the SMS is
    # deleted after all. Deleting on the first failure lost a T-Bank SMS on 2026-10-06 whose
    # PDU parses fine; one that never parses must not stay on the SIM forever, and its hex
    # stays in the raw AT+CMGL dump of the log.
    param([string]$pduKey)
    $Script:ParseFailures[$pduKey] = 1 + [int]$Script:ParseFailures[$pduKey]
    return $Script:ParseFailures[$pduKey] -ge $Script:MaxParseAttempts
}

function Cleanup-ProcessedPdus {
    # Pending parts are not dropped by age: Process-IncompleteMultipart flushes them to the
    # archive. Dropping them here while the modem was missing lost parts already off the SIM.
    $currentTime = Get-Date
    foreach ($pduKey in @($Script:ProcessedPdus.Keys)) {
        try {
            $age = ($currentTime - [datetime]::ParseExact($Script:ProcessedPdus[$pduKey], "yyyy-MM-dd HH:mm:ss", $null)).TotalHours
            if ($age -gt $Script:PduMemoryHours) {
                $Script:ProcessedPdus.Remove($pduKey)
            }
        } catch {
            $Script:ProcessedPdus.Remove($pduKey)
        }
    }
}

function Save-Parts {
    param([hashtable]$parts)
    try {
        $pendingData = @{
            PendingMessages = $parts
            ProcessedPdus = $Script:ProcessedPdus
            LastUpdate = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }
        $json = $pendingData | ConvertTo-Json -Depth 5
        # Write aside and swap in one step: a kill or power loss mid-write must not leave
        # a truncated parts.json, which Load-Parts would drop together with all pending parts.
        $tmpPath = "$pendingPath.tmp"
        Out-File -FilePath $tmpPath -InputObject $json -Encoding UTF8
        if (Test-Path $pendingPath) {
            # [NullString]: a plain $null reaches .NET as "" and Replace rejects it as a path.
            [System.IO.File]::Replace($tmpPath, $pendingPath, [NullString]::Value)
        } else {
            [System.IO.File]::Move($tmpPath, $pendingPath)
        }
    } catch {
        Write-Host "Error saving parts: $_"
    }
}

function Load-Parts {
    try {
        if (Test-Path $pendingPath) {
            $json = Get-Content -Path $pendingPath -Raw -Encoding UTF8
            $data = $json | ConvertFrom-Json
            $Script:PendingMessages = @{}
            
            foreach ($property in $data.PendingMessages.PSObject.Properties) {
                $pendingData = $property.Value

                # Convert ReceivedParts from PSCustomObject back to Hashtable
                $partsHashtable = @{}
                if ($pendingData.ReceivedParts) {
                    foreach ($partProp in $pendingData.ReceivedParts.PSObject.Properties) {
                        $partsHashtable[$partProp.Name] = $partProp.Value
                    }
                }

                # Convert OriginalIndices to array
                $indices = @()
                if ($pendingData.OriginalIndices) {
                    $indices = @($pendingData.OriginalIndices)
                }

                $Script:PendingMessages[$property.Name] = @{
                    Phone = $pendingData.Phone
                    PhoneName = $pendingData.PhoneName
                    Date = $pendingData.Date
                    Time = $pendingData.Time
                    TotalParts = [int]$pendingData.TotalParts
                    ReceivedParts = $partsHashtable
                    OriginalIndices = $indices
                    Timestamp = $pendingData.Timestamp
                    LastUpdated = $pendingData.LastUpdated
                }
            }

            # Restore archived PDUs so a restart does not archive and send again what is
            # still on the SIM after a failed AT+CMGD.
            if ($data.ProcessedPdus) {
                $Script:ProcessedPdus = @{}
                foreach ($pduProp in $data.ProcessedPdus.PSObject.Properties) {
                    $Script:ProcessedPdus[$pduProp.Name] = $pduProp.Value
                }
            }
        }
    } catch {
        Write-Host "Error loading pending messages: $_"
    }
}

function Send-SmsEmail {
    param([array]$messages)
    $mes = $null; $smtp = $null
    try {
        if ($messages.Count -eq 0) { return $false }
        $sender = $messages[0].PhoneName -replace '[\x00-\x1F\x7F-\x9F]', ''
        $mes = New-Object Net.Mail.MailMessage
        $mes.From = "${sender} <${sender}@sms.example.invalid>"
        $mes.To.Add($email)
        $mes.Subject = "$($messages[0].Date) $($messages[0].Time)"
        $mes.IsBodyHTML = $true
        $senderEscaped = [System.Net.WebUtility]::HtmlEncode($sender)
        $body = "<h3>SMS from " + $senderEscaped + "</h3><ul>"
        foreach ($msg in $messages) {
            $textEscaped = [System.Net.WebUtility]::HtmlEncode($msg.Text)
            $body += "<li><b>$($msg.Date) $($msg.Time)</b>:<br>$textEscaped</li>"
        }
        $body += "</ul>"
        $mes.Body = $body
        $mes.BodyEncoding = [System.Text.Encoding]::UTF8
        $smtp = New-Object Net.Mail.SmtpClient($mail_srv, $mail_port)
        $smtp.EnableSsl = $true
        $smtp.Credentials = New-Object System.Net.NetworkCredential($login, $pass)
        Write-Host "Sending email for $sender..."
        $smtp.Send($mes)
        Write-Host "Email sent successfully for $sender"
        return $true
    } catch {
        Write-Host "Failed to send email: $_"
        return $false
    } finally {
        # SmtpClient holds its connection until disposed: the loop never ends, so free it.
        if ($mes) { $mes.Dispose() }
        if ($smtp) { $smtp.Dispose() }
    }
}

function Format-TelegramText {
    param([array]$messages)
    if ($messages.Count -eq 0) { return "" }
    $sender = $messages[0].PhoneName -replace '[\x00-\x1F\x7F-\x9F]', ''
    $senderEscaped = $sender -replace '[&]','&amp;' -replace '[<]','&lt;' -replace '[>]','&gt;'
    $text = "<b>SMS from " + $senderEscaped + "</b>`n"
    foreach ($msg in $messages) {
        $msgText = $msg.Text -replace '[&]','&amp;' -replace '[<]','&lt;' -replace '[>]','&gt;'
        $text += "`n<b>$($msg.Date) $($msg.Time)</b>`n" + $msgText + "`n"
    }
    return $text
}

function Split-TelegramText {
    # Telegram rejects a message over 4096 chars. Split on line breaks; a single line over
    # the limit is cut by length, never inside an HTML entity or a surrogate pair.
    param([string]$text, [int]$maxLen = 4096)
    $chunks = [System.Collections.Generic.List[string]]::new()
    $chunk = ""
    foreach ($line in $text -split "`n") {
        if ($chunk.Length -gt 0 -and ($chunk.Length + $line.Length + 1) -gt $maxLen) {
            $chunks.Add($chunk)
            $chunk = ""
        }
        while ($line.Length -gt $maxLen) {
            $cut = $maxLen
            $amp = $line.LastIndexOf('&', $cut - 1)
            if ($amp -gt 0 -and $line.IndexOf(';', $amp) -ge $cut) { $cut = $amp }
            if ([char]::IsHighSurrogate($line[$cut - 1])) { $cut-- }
            $chunks.Add($line.Substring(0, $cut))
            $line = $line.Substring($cut)
        }
        if ($chunk.Length -gt 0) { $chunk += "`n" }
        $chunk += $line
    }
    if ($chunk.Length -gt 0) { $chunks.Add($chunk) }
    return ,$chunks
}

function Send-SmsTelegram {
    param([array]$messages)
    try {
        if ($messages.Count -eq 0) { return $false }
        if (-not $tg_token -or $tg_token -eq "YOUR_BOT_TOKEN") { return $false }
        if (-not $tg_chat_id -or $tg_chat_id -eq "YOUR_CHAT_ID") { return $false }

        $text = Format-TelegramText $messages
        $sender = $messages[0].PhoneName -replace '[\x00-\x1F\x7F-\x9F]', ''
        $url = "https://api.telegram.org/bot" + $tg_token + "/sendMessage"

        $chunks = Split-TelegramText $text
        # A failed chunk does not stop the rest: the notification counts as sent if any
        # chunk got through, and the lost ones are named in the log.
        $sent = 0
        for ($n = 0; $n -lt $chunks.Count; $n++) {
            $body = @{
                chat_id    = $tg_chat_id
                text       = $chunks[$n]
                parse_mode = "HTML"
            } | ConvertTo-Json
            $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)
            try {
                Invoke-RestMethod -Uri $url -Method Post -Body $bodyBytes -ContentType "application/json; charset=utf-8" | Out-Null
                $sent++
            } catch {
                Write-Host "Failed to send Telegram chunk $($n + 1)/$($chunks.Count): $_"
                Write-LogFile "[$(Get-Date -Format 'u')] TELEGRAM CHUNK FAILED $($n + 1)/$($chunks.Count) for $sender : $_"
            }
        }
        if ($sent -eq 0) { return $false }
        Write-Host "Telegram sent ($sent/$($chunks.Count) chunks) for $sender"
        return $true
    } catch {
        Write-Host "Failed to send Telegram: $_"
        return $false
    }
}

function Read-AtReply {
    # Read until the modem sends a final result code (OK/ERROR) or the timeout elapses.
    # Every command must consume its own final code: a late OK left over from an init
    # command would otherwise end the AT+CMGL read before the message list arrives.
    param($port, [int]$timeoutMs)
    $reply = ""
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        $reply += $port.ReadExisting()
        if ($reply -match "\r\n(OK|ERROR)\r\n") { break }
    }
    return $reply
}

function Remove-ModemMessage {
    # AT+CMGD erases the SMS from the SIM for good: report it deleted only on the modem's OK.
    # A reply that never came is dropped from the buffer so a late OK cannot end the next
    # command's read; the SMS, if still there, is re-read and deleted again (ProcessedPdus).
    param($port, [int]$index, [int]$timeoutMs = 5000)
    $port.Write("AT+CMGD=$index`r")
    $reply = Read-AtReply $port $timeoutMs
    if ($reply -match "\r\nOK\r\n") {
        Write-Host "Deleted message index $index"
        return $true
    }
    if ($reply -match "ERROR") {
        Write-Host "WARNING: Failed to delete index $index : $reply"
        Write-LogFile "[$(Get-Date -Format 'u')] DELETE FAILED index $index : $reply"
    } else {
        $port.DiscardInBuffer()
        Write-Host "WARNING: No reply to deleting index $index"
        Write-LogFile "[$(Get-Date -Format 'u')] DELETE NO REPLY index $index : $reply"
    }
    return $false
}

# ── USB self-healing ─────────────────────────────────────────────────────────

function Set-ModemPowerPolicy {
    # Disable USB Selective Suspend per-device for live VID_12D1 instances.
    # Idempotent. Called once after the modem first appears in Status=OK.
    try {
        $devs = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            $_.InstanceId -like "USB\VID_12D1*" -and $_.Status -eq "OK"
        }
        foreach ($d in $devs) {
            $applied = @()
            $key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.InstanceId)\Device Parameters"
            if (-not (Test-Path $key)) {
                New-Item -Path $key -Force -ErrorAction SilentlyContinue | Out-Null
            }
            if (Test-Path $key) {
                Set-ItemProperty -Path $key -Name "SelectiveSuspendEnabled" -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
                Set-ItemProperty -Path $key -Name "EnhancedPowerManagementEnabled" -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
                $applied += "registry"
            }
            $wmi = Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
                Where-Object { $_.InstanceName -like "*$($d.InstanceId.Replace('\','*'))*" }
            if ($wmi) {
                Set-CimInstance -InputObject $wmi -Property @{ Enable = $false } -ErrorAction SilentlyContinue
                $applied += "wmi"
            }
            $tag = if ($applied.Count -gt 0) { ($applied -join '+') } else { 'NONE' }
            Write-LogFile "[$(Get-Date -Format 'u')] Power policy [$tag] for $($d.InstanceId)"
        }
        Write-Host "Power policy applied to $($devs.Count) modem instance(s)"
    } catch {
        Write-Host "Set-ModemPowerPolicy failed: $_"
    }
}

function Try-ModemRescan {
    try {
        & pnputil /scan-devices 2>&1 | Out-Null
        Write-Host "pnputil /scan-devices issued"
    } catch {
        Write-Host "scan-devices failed: $_"
    }
}

function Try-RestartRootHubs {
    try {
        $hubs = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            $_.InstanceId -like "USB\ROOT_HUB30\*" -and $_.Status -eq "OK"
        }
        foreach ($h in $hubs) {
            & pnputil /restart-device $h.InstanceId 2>&1 | Out-Null
            Write-Host "Restarted USB root hub: $($h.InstanceId)"
        }
    } catch {
        Write-Host "Restart-RootHubs failed: $_"
    }
}

if ($dotSourced) { return }

# Initialization
$Script:ModemMissingCount  = 0
$Script:PowerPolicyApplied = $false
Load-Parts
Write-Host "=== PDU SMS PROCESSOR STARTED ==="
Write-Host "Pending multipart messages: $($Script:PendingMessages.Count)"

# Main loop
while ($true) {
    $currentTime = Get-Date -Format 'HH:mm:ss'
    Write-Host "[$currentTime] Checking for messages... (Pending: $($Script:PendingMessages.Count))"
    
    Cleanup-ProcessedPdus

    $portName = Get-ModemPort
    if ($portName) {
        # NOTE: heartbeat is NOT refreshed here. Finding a COM device only proves the
        # modem enumerated, not that it answers AT. The heartbeat is written later,
        # after a successful AT+CMGL reply, so a hung-but-visible modem alerts.
        if ($Script:ModemMissingCount -gt 0) {
            Write-Host "Modem recovered after $($Script:ModemMissingCount) missing iterations"
            Write-LogFile "[$(Get-Date -Format 'u')] MODEM RECOVERED on $portName after $($Script:ModemMissingCount) missing iterations"
        }
        $Script:ModemMissingCount = 0
        if (-not $Script:PowerPolicyApplied) {
            Set-ModemPowerPolicy
            $Script:PowerPolicyApplied = $true
        }
    } else {
        $Script:ModemMissingCount++
        Write-Host "Modem not found (attempt $($Script:ModemMissingCount)), waiting..."
        if ($Script:ModemMissingCount -eq 4) {
            Write-LogFile "[$(Get-Date -Format 'u')] MODEM MISSING 4x (~1 min) - calling pnputil /scan-devices"
            Try-ModemRescan
        }
        if ($Script:ModemMissingCount -eq 12) {
            Write-LogFile "[$(Get-Date -Format 'u')] MODEM MISSING 12x (~3 min) - restarting USB root hubs"
            Try-RestartRootHubs
        }
        Start-Sleep -Seconds 15
        continue
    }
    
    try {
        $sp = New-Object System.IO.Ports.SerialPort($portName, 9600)
        $sp.WriteTimeout = 500
        $sp.ReadTimeout = 5000
        $sp.DtrEnable = $true
        if ($sp.IsOpen) { $sp.Close() }
        try {
            $sp.Open()
        } catch {
            Write-Host "Failed to open port, waiting..."
            Start-Sleep -Seconds 5
            continue
        }
        if ($sp.IsOpen) {
            # Configure modem for PDU mode
            $commands = @(
                "AT",
                "AT^CURC=0",
                "AT+CPMS=`"ME`",`"ME`",`"ME`"",
                "AT+CMGF=0",  # PDU mode
                "AT+CSDH=1"
            )
            foreach ($cmd in $commands) {
                $sp.Write("$cmd`r")
                $response = Read-AtReply $sp 2000
            }

            # Check for messages in PDU mode.
            # Read until the modem returns a final result code (OK/ERROR) or a max
            # wait elapses. A fixed 3s sleep + single ReadExisting truncated long
            # multi-SMS dumps -> PDU parse errors / lost messages.
            $sp.Write("AT+CMGL=4`r")  # 4 = all messages
            $response = Read-AtReply $sp 10000

            # Heartbeat: mark healthy ONLY when the modem actually answered AT+CMGL
            # (final OK/ERROR or a +CMGL line). An enumerated-but-hung modem returns
            # nothing here, so Check_SMS will correctly alert.
            if ($response -match "\r\n(OK|ERROR)\r\n" -or $response -match "\+CMGL:") {
                Update-CheckFile
            }

            $readyMessages   = @{}   # Group by sender
            $indicesToDelete = @()   # Modem indices safe to delete (after archive)
            $newPduKeys      = @()   # PDUs read for the first time, remembered once archived

            if ($response -match "\+CMGL:") {
                Write-Host "Found PDU messages, processing..."
                Write-LogFile ""
                Write-LogFile "--------------------------------------------------"
                Write-LogFile ""
                Write-LogFile (Get-Date -Format 'u')
                Write-LogFile ""
                Write-LogFile "AT+CMGL Response (raw):"
                Write-LogFile $response

                # Process messages
                $rawMessages = $response -split '(?=\+CMGL:)' | Where-Object { $_ -match '\+CMGL:' }

                foreach ($rawMsg in $rawMessages) {
                    if ($rawMsg -match '\+CMGL:\s*(\d+),(\d+),[^,]*,(\d+)\s*([0-9A-Fa-f]+)') {
                        $index = [int]$matches[1]
                        $pduData = $matches[4].Trim() -replace '\s', ''
                        $pduKey = Get-PduKey $pduData
                        if ($Script:ProcessedPdus.ContainsKey($pduKey)) {
                            Write-Host "Index $index was processed before and its deletion failed: deleting again"
                            $indicesToDelete += $index
                            continue
                        }
                        $messageInfo = Parse-PDU-Message $pduData $index
                        if (-not $messageInfo) {
                            $giveUp = Test-ParseGiveUp $pduKey
                            Write-LogFile "[$(Get-Date -Format 'u')] PARSE FAILED index $index, attempt $($Script:ParseFailures[$pduKey])/$($Script:MaxParseAttempts)$(if ($giveUp) { ' - deleting' })"
                            if ($giveUp) {
                                $newPduKeys += $pduKey
                                $indicesToDelete += $index
                            }
                            continue
                        }
                        $Script:ParseFailures.Remove($pduKey)
                        $newPduKeys += $pduKey
                        Write-LogFile ""
                        Write-LogFile "--------------------------------------------------"
                        Write-LogFile ""
                        Write-LogFile (Get-Date -Format 'u')
                        Write-LogFile ""
                        Write-LogFile "[$index sms]"
                        Write-LogFile "$($messageInfo.Phone)  $($messageInfo.Date)  $($messageInfo.Time) :: $($messageInfo.Text)"
                        
                        # Process message
                        if ($messageInfo.IsMultipart) {
                            $completeMessage = Process-MultipartMessage $messageInfo
                            if ($completeMessage) {
                                $sender = $completeMessage.PhoneName
                                if (-not $readyMessages.ContainsKey($sender)) {
                                    $readyMessages[$sender] = @()
                                }
                                $readyMessages[$sender] += $completeMessage
                            }
                            $indicesToDelete += $index
                        } else {
                            $singleMessage = Process-SingleMessage $messageInfo
                            $sender = $singleMessage.PhoneName
                            if (-not $readyMessages.ContainsKey($sender)) {
                                $readyMessages[$sender] = @()
                            }
                            $readyMessages[$sender] += $singleMessage
                            $indicesToDelete += $index
                        }
                    }
                }

                Write-LogFile "= = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = "
            }

            # Flush overdue multipart messages only after this pass's parts were added: flushing
            # before AT+CMGL split a message whose missing part arrived in this very read.
            # Add them to ready (grouped by sender) — always, even if no CMGL messages
            $incompleteMessages = Process-IncompleteMultipart
            if ($incompleteMessages.Count -gt 0) {
                foreach ($incompleteMsg in $incompleteMessages) {
                    $sender = $incompleteMsg.PhoneName
                    if (-not $readyMessages.ContainsKey($sender)) {
                        $readyMessages[$sender] = @()
                    }
                    $readyMessages[$sender] += $incompleteMsg
                }
            }

            # Persist pending multipart state BEFORE deleting anything from the modem,
            # so a crash between AT+CMGD and disk write cannot lose parts held only in memory.
            Save-Parts $Script:PendingMessages

            # Archive + notify per sender.
            # Archive is a local, reliable write and runs UNCONDITIONALLY so an SMS is
            # never lost when both notification channels fail. Notifications are best-effort.
            if ($readyMessages.Count -gt 0) {
                $processedCount = ($readyMessages.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum
                Write-Host "Processing $processedCount messages for $($readyMessages.Count) senders"

                foreach ($sender in $readyMessages.Keys) {
                    $senderMessages = $readyMessages[$sender]
                    if ($senderMessages.Count -gt 0) {
                        foreach ($msg in $senderMessages) {
                            Write-ArchiveFile -message $msg
                        }
                        Write-Host "Sending $($senderMessages.Count) messages for $sender"
                        $emailSent = Send-SmsEmail -messages $senderMessages
                        $tgSent = Send-SmsTelegram -messages $senderMessages
                        if (-not ($emailSent -or $tgSent)) {
                            Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY FAILED for $sender ($($senderMessages.Count) msg) - archived, no email/telegram"
                        }
                    }
                }
            }

            # Remember the PDUs now that they are archived (multipart parts: saved in pending),
            # before deleting: one still on the SIM after a failed AT+CMGD is not sent twice.
            if ($newPduKeys.Count -gt 0) {
                $now = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                foreach ($pduKey in $newPduKeys) { $Script:ProcessedPdus[$pduKey] = $now }
                Save-Parts $Script:PendingMessages
            }

            # Delete processed messages from the modem LAST — only after they have been
            # archived (and a notification attempted). Deleting before send/archive risked
            # losing SMS on notification failure.
            if ($indicesToDelete.Count -gt 0) {
                $uniqueIndicesToDelete = $indicesToDelete | Sort-Object | Get-Unique
                foreach ($indexToDelete in $uniqueIndicesToDelete) {
                    Remove-ModemMessage $sp $indexToDelete | Out-Null
                }
            }
        }
    } catch {
        Write-Host "Error: $_"
        Write-LogFile "[$(Get-Date -Format 'u')] ERROR: $_"
    } finally {
        if ($sp) {
            if ($sp.IsOpen) { $sp.Close() }
            $sp.Dispose()
        }
    }
    Write-Host "wait 15 sec ..."
    Start-Sleep -Seconds 15
}
