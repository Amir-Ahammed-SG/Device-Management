[CmdletBinding(SupportsShouldProcess=$true)]
param([switch]$MenuRun)
$ErrorActionPreference='Stop'

function Get-PaymentEndpointServices {
    @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object {
        $_.State -eq 'Running' -and ($_.Name -match '^AspPayment|^SubwayLocal$' -or $_.DisplayName -match 'Payment\s*Middleware|AspPayment' -or $_.PathName -match 'Kiosk Payment Middleware\.exe')
    } | Sort-Object Name)
}

function Get-PaymentEndpointContext {
    param($Service)
    $command=[Environment]::ExpandEnvironmentVariables([string]$Service.PathName).Trim()
    $match=[regex]::Match($command,'^(?:"(?<Path>[^"]+\.exe)"|(?<Path>.+?\.exe))\s*$',[Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if(-not $match.Success -or $match.Groups['Path'].Value -notmatch '^[A-Za-z]:\\'){throw 'Service command is ambiguous; no changes made.'}
    $exe=[IO.Path]::GetFullPath($match.Groups['Path'].Value)
    if([IO.Path]::GetFileName($exe) -in @('dotnet.exe','cmd.exe','powershell.exe','pwsh.exe','svchost.exe','nssm.exe','winsw.exe')){throw 'Hosted service configuration requires manual review.'}
    if(-not (Test-Path -LiteralPath $exe -PathType Leaf)){throw 'Payment Service executable is unavailable.'}
    $pidValue=[uint32]$Service.ProcessId
    if(-not $pidValue){throw 'Running service process identity is unavailable.'}
    $processes=@(Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = '+$pidValue) -ErrorAction Stop)
    if($processes.Count -ne 1 -or [string]$processes[0].ExecutablePath -ine $exe){throw 'Service process identity could not be verified.'}
    $actual=[regex]::Match([string]$processes[0].CommandLine,'^(?:"(?<Path>[^"]+\.exe)"|(?<Path>.+?\.exe))\s*$',[Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if(-not $actual.Success -or $actual.Groups['Path'].Value -ine $exe){throw 'Service process arguments are ambiguous; no changes made.'}
    $path=Join-Path ([IO.Path]::GetDirectoryName($exe)) 'appsettings.json'
    if(-not (Test-Path -LiteralPath $path -PathType Leaf)){throw 'Payment Service appsettings.json is unavailable.'}
    [pscustomobject]@{Name=[string]$Service.Name;Path=$path;Executable=$exe;Command=$command;ProcessId=$pidValue;StartedUtc=if($processes[0].CreationDate -is [datetime]){$processes[0].CreationDate.ToUniversalTime()}else{$null}}
}

function Read-PaymentEndpointFile {
    param([string]$Path)
    $bytes=[IO.File]::ReadAllBytes($Path);$offset=0;$encoding=[Text.UTF8Encoding]::new($false,$true)
    if($bytes.Length -ge 4 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254 -and $bytes[2] -eq 0 -and $bytes[3] -eq 0){$offset=4;$encoding=[Text.UTF32Encoding]::new($false,$true,$true)}
    elseif($bytes.Length -ge 4 -and $bytes[0] -eq 0 -and $bytes[1] -eq 0 -and $bytes[2] -eq 254 -and $bytes[3] -eq 255){$offset=4;$encoding=[Text.UTF32Encoding]::new($true,$true,$true)}
    elseif($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191){$offset=3}
    elseif($bytes.Length -ge 2 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254){$offset=2;$encoding=[Text.UnicodeEncoding]::new($false,$true,$true)}
    elseif($bytes.Length -ge 2 -and $bytes[0] -eq 254 -and $bytes[1] -eq 255){$offset=2;$encoding=[Text.UnicodeEncoding]::new($true,$true,$true)}
    if($bytes.Length -eq 0 -or $bytes.Length -gt 8MB){throw 'appsettings.json is empty or too large; no changes made.'}
    [pscustomobject]@{Bytes=$bytes;Text=$encoding.GetString($bytes,$offset,$bytes.Length-$offset);Encoding=$encoding;PreambleLength=$offset}
}

function ConvertFrom-PaymentEndpointJson {
    param([Parameter(Mandatory=$true)][string]$Text)
    $output=New-Object Text.StringBuilder;$inString=$false;$escaped=$false;$lineComment=$false;$blockComment=$false
    for($i=0;$i -lt $Text.Length;$i++){
        $character=$Text[$i];$next=if($i+1 -lt $Text.Length){$Text[$i+1]}else{[char]0}
        if($lineComment){if($character -in @("`r","`n")){$lineComment=$false;[void]$output.Append($character)};continue}
        if($blockComment){if($character -eq '*' -and $next -eq '/'){$blockComment=$false;$i++;continue};if($character -in @("`r","`n")){[void]$output.Append($character)};continue}
        if($inString){[void]$output.Append($character);if($escaped){$escaped=$false;continue};if($character -eq '\'){$escaped=$true;continue};if($character -eq '"'){$inString=$false};continue}
        if($character -eq '"'){$inString=$true;[void]$output.Append($character);continue}
        if($character -eq '/' -and $next -eq '/'){$lineComment=$true;$i++;continue}
        if($character -eq '/' -and $next -eq '*'){$blockComment=$true;$i++;continue}
        [void]$output.Append($character)
    }
    if($blockComment){throw 'appsettings.json contains an unterminated block comment.'}
    ConvertFrom-Json -InputObject $output.ToString() -ErrorAction Stop
}

function Get-PaymentEndpointEdits {
    param([string]$Text)
    $null=ConvertFrom-PaymentEndpointJson $Text
    $tokens=@([regex]::Matches($Text,'"(?:\\.|[^"\\])*"|//[^\r\n]*|/\*[\s\S]*?\*/|[{}\[\]:,]|[^\s{}\[\]:,]+') | Where-Object {$_.Value -notmatch '^/[/\*]'})
    if(-not $tokens.Count -or $tokens[0].Value -ne '{' -or $tokens[-1].Value -ne '}'){throw 'appsettings.json must be one JSON object.'}
    $keys=@('MonitoringServiceBaseUrl','CmsGatewayBaseUrl','OrderServiceBaseUrl');$seen=@{};$edits=New-Object 'Collections.Generic.List[object]';$changes=New-Object 'Collections.Generic.List[object]';$depth=0
    for($i=0;$i -lt $tokens.Count;$i++){
        $token=$tokens[$i]
        if($token.Value -in @('{','[')){$depth++;continue};if($token.Value -in @('}',']')){$depth--;continue}
        if($depth -ne 1 -or $token.Value -notmatch '^"' -or $i+2 -ge $tokens.Count -or $tokens[$i+1].Value -ne ':'){continue}
        $key=ConvertFrom-Json -InputObject $token.Value -ErrorAction Stop;if($key -notin $keys){continue}
        if($seen.ContainsKey($key)){throw ('Duplicate endpoint '+$key+' requires manual review.')};$seen[$key]=$true
        $valueToken=$tokens[$i+2];if($valueToken.Value -notmatch '^"'){throw ('Endpoint '+$key+' is not a JSON string; no changes made.')}
        $value=ConvertFrom-Json -InputObject $valueToken.Value -ErrorAction Stop;$uri=$null
        if(-not [Uri]::TryCreate([string]$value,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -ne 'https'){continue}
        if($uri.DnsSafeHost -notin @('msblocks.selise.biz','msblocks.selisestage.com')){continue}
        $new='https://app.ordermonkey.com'+$uri.PathAndQuery+$uri.Fragment
        $edits.Add([pscustomobject]@{Index=$valueToken.Index;Length=$valueToken.Length;Text=($new|ConvertTo-Json -Compress)})
        $changes.Add([pscustomobject]@{Setting=$key;Before=$value;After=$new})
    }
    [pscustomobject]@{Edits=$edits.ToArray();Changes=$changes.ToArray()}
}

function Set-PaymentEndpointFile {
    param([string]$Path,$Original,$Plan)
    if(-not $Plan.Changes.Count){return $null}
    $text=$Original.Text;foreach($edit in @($Plan.Edits|Sort-Object Index -Descending)){$text=$text.Remove($edit.Index,$edit.Length).Insert($edit.Index,$edit.Text)}
    $null=ConvertFrom-PaymentEndpointJson $text
    $body=$Original.Encoding.GetBytes($text);$candidate=New-Object byte[] ($Original.PreambleLength+$body.Length)
    if($Original.PreambleLength){[Buffer]::BlockCopy($Original.Bytes,0,$candidate,0,$Original.PreambleLength)}
    [Buffer]::BlockCopy($body,0,$candidate,$Original.PreambleLength,$body.Length)
    $stream=$null;$written=$false;$backup=Join-Path 'C:\Restore Points' ('appsettings.json.'+[guid]::NewGuid().ToString('N')+'.bak')
    try{
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($backup))
        $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $current=New-Object byte[] ([int]$stream.Length);$stream.Position=0;$read=0;while($read -lt $current.Length){$n=$stream.Read($current,$read,$current.Length-$read);if(-not $n){throw 'Configuration read was incomplete.'};$read+=$n}
        if([Convert]::ToBase64String($current) -cne [Convert]::ToBase64String($Original.Bytes)){throw 'appsettings.json changed during inspection; no changes made.'}
        [IO.File]::WriteAllBytes($backup,$Original.Bytes);if([Convert]::ToBase64String([IO.File]::ReadAllBytes($backup)) -cne [Convert]::ToBase64String($Original.Bytes)){throw 'Backup verification failed; no changes made.'}
        $written=$true;$stream.Position=0;$stream.Write($candidate,0,$candidate.Length);$stream.SetLength($candidate.Length);$stream.Flush($true)
        $check=New-Object byte[] ([int]$stream.Length);$stream.Position=0;$read=0;while($read -lt $check.Length){$n=$stream.Read($check,$read,$check.Length-$read);if(-not $n){throw 'File readback was incomplete.'};$read+=$n}
        if([Convert]::ToBase64String($check) -cne [Convert]::ToBase64String($candidate)){throw 'File readback did not match.'}
        [pscustomobject]@{Backup=$backup;Bytes=$candidate}
    }catch{
        $reason=$_.Exception.Message
        if($written -and $stream){try{$stream.Position=0;$stream.Write($Original.Bytes,0,$Original.Bytes.Length);$stream.SetLength($Original.Bytes.Length);$stream.Flush($true);$reason+=' Original file restored.'}catch{$reason+=' Original file restoration requires manual verification.'}}
        throw $reason
    }finally{if($stream){$stream.Dispose()}}
}

function Wait-PaymentEndpointState {
    param([string]$Name,[string]$State)
    $timer=[Diagnostics.Stopwatch]::StartNew();do{$service=Get-CimInstance -ClassName Win32_Service -Filter ("Name='"+$Name.Replace("'","''")+"'") -ErrorAction Stop;if($service.State -eq $State){return $service};Start-Sleep -Milliseconds 500}while($timer.Elapsed.TotalSeconds -lt 30)
    throw ('Service did not reach '+$State+' within 30 seconds.')
}

function Invoke-PaymentEndpointMigration {
    try{
        if(-not [Environment]::Is64BitProcess){throw 'Run 64-bit Windows PowerShell.'}
        $services=@(Get-PaymentEndpointServices);if(-not $services.Count){throw 'No running Payment Service found.'}
        $service=$services[0]
        if($services.Count -gt 1){for($i=0;$i -lt $services.Count;$i++){Write-Host ('  [{0}] {1}' -f ($i+1),$services[$i].Name)};do{$n=0;$valid=[int]::TryParse(([string](Read-Host 'Select Payment Service')).Trim(),[ref]$n)}while(-not $valid -or $n -lt 1 -or $n -gt $services.Count);$service=$services[$n-1]}
        $context=Get-PaymentEndpointContext $service
        if($null -eq $context.StartedUtc){throw 'Payment Service process start time is unavailable; no changes made.'}
        $original=Read-PaymentEndpointFile $context.Path;$plan=Get-PaymentEndpointEdits $original.Text
        $fileVersion=[Diagnostics.FileVersionInfo]::GetVersionInfo($context.Executable).FileVersion;$paymentVersion=$null
        foreach($versionFile in @((Join-Path (Split-Path $context.Executable -Parent) 'version.txt'),(Join-Path (Split-Path (Split-Path $context.Executable -Parent) -Parent) 'version.txt'))){
            if(Test-Path -LiteralPath $versionFile -PathType Leaf){$candidate=([IO.File]::ReadAllText($versionFile)).Trim();$parsed=$null;if([version]::TryParse($candidate,[ref]$parsed)){$paymentVersion=$candidate;break}}
        }
        if([string]::IsNullOrWhiteSpace($paymentVersion)){$paymentVersion=$fileVersion};if([string]::IsNullOrWhiteSpace($paymentVersion)){$paymentVersion='Not detected'}
        Write-Host ('  Payment Service version: '+$paymentVersion)
        Write-Host ('  Service: '+$context.Name);Write-Host ('  Config : '+$context.Path)
        if(-not $plan.Changes.Count){Write-Host '  Already up to date: no endpoint URLs need migration. No changes made; service restart not needed.' -ForegroundColor Green;return [pscustomobject]@{Status='Pass';Message='Already up to date; no endpoint changes or service restart needed.';ReturnToMenu=$false}}
        foreach($change in $plan.Changes){Write-Host ('  '+$change.Setting+': '+$change.Before+' -> '+$change.After)}
        do{$answer=([string](Read-Host '  Replace these endpoints and restart the selected Payment Service? [Y/N]')).Trim()}while($answer -notin @('Y','N'))
        if($answer -eq 'N'){Write-Host '  Cancelled; no changes made.';return [pscustomobject]@{Status='Skipped';Message='Cancelled; no changes made.';ReturnToMenu=$true}}
        if(-not (Test-PaymentEndpointAdministrator)){throw 'Administrator rights are required to update and restart the Payment Service.'}
        $changeResult=Set-PaymentEndpointFile $context.Path $original $plan
        Write-Host ('  File readback: Verified. Backup: '+$changeResult.Backup) -ForegroundColor Green
        $stopAttempted=$false;$started=$false
        try{
            $fresh=Get-CimInstance -ClassName Win32_Service -Filter ("Name='"+$context.Name.Replace("'","''")+"'") -ErrorAction Stop
            $current=Get-PaymentEndpointContext $fresh
            if($current.ProcessId -ne $context.ProcessId -or $current.Command -cne $context.Command){throw 'Service process changed before restart.'}
            $stopAttempted=$true;$response=Invoke-CimMethod -InputObject $fresh -MethodName StopService -ErrorAction Stop;if($response.ReturnValue -ne 0){throw ('Service stop refused (code '+$response.ReturnValue+').')}
            [void](Wait-PaymentEndpointState $context.Name 'Stopped')
            $stopped=Get-CimInstance -ClassName Win32_Service -Filter ("Name='"+$context.Name.Replace("'","''")+"'") -ErrorAction Stop
            $response=Invoke-CimMethod -InputObject $stopped -MethodName StartService -ErrorAction Stop;if($response.ReturnValue -ne 0){throw ('Service start refused (code '+$response.ReturnValue+').')}
            $running=Wait-PaymentEndpointState $context.Name 'Running';$new=Get-PaymentEndpointContext $running
            if($new.ProcessId -eq $context.ProcessId -or ($context.StartedUtc -and $new.StartedUtc -le $context.StartedUtc)){throw 'New service process identity could not be verified.'};$started=$true
            Start-Sleep -Seconds 3
            $running=Get-CimInstance -ClassName Win32_Service -Filter ("Name='"+$context.Name.Replace("'","''")+"'") -ErrorAction Stop;$verified=Get-PaymentEndpointContext $running
            if($verified.ProcessId -ne $new.ProcessId -or $running.State -ne 'Running'){throw 'Service did not remain running after restart.'}
            $actual=Read-PaymentEndpointFile $context.Path;$runtime=ConvertFrom-PaymentEndpointJson $actual.Text
            foreach($item in $plan.Changes){$p=$runtime.PSObject.Properties|Where-Object Name -CEQ $item.Setting|Select-Object -First 1;if(-not $p -or $p.Value -cne $item.After){throw ('Endpoint readback failed: '+$item.Setting)}}
            $logs=@();$logNote='No new Payment Middleware log could be verified.'
            $errors=@();$startup=@();$logLines=@()
            if(Test-Path -LiteralPath 'C:\Logs' -PathType Container){$logs=@(Get-ChildItem -LiteralPath 'C:\Logs' -File -Filter 'Payment_Middleware_*.txt' -ErrorAction Stop|Where-Object {$_.LastWriteTimeUtc -ge $new.StartedUtc}|Sort-Object LastWriteTimeUtc -Descending|Select-Object -First 3)}
            if($logs.Count){$logLines=@(foreach($file in $logs){Get-Content -LiteralPath $file.FullName -Tail 100 -ErrorAction Stop});$errors=@($logLines|Where-Object {$_ -match '\[(ERR|FTL)\]'});$startup=@($logLines|Where-Object {$_ -match 'Application has started\.'});$logNote='New log: '+$logs[0].FullName+'; startup marker: '+$(if($startup.Count){'Found'}else{'Not found'})+'; error/fatal lines: '+$errors.Count}
            $nexiMode=([string]$runtime.PaymentService).Trim() -ieq 'NEXIDE';$nexiExpected=0;$nexiCompleted=$false;$nexiLogins=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            if($nexiMode){
                foreach($line in $logLines){
                    $initializing=[regex]::Match([string]$line,'Initializing NexiDe payment terminals\. TotalTerminalCount:\s*(?<Count>\d+)',[Text.RegularExpressions.RegexOptions]::IgnoreCase)
                    if($initializing.Success){$nexiExpected=[int]$initializing.Groups['Count'].Value;$nexiCompleted=$false;$nexiLogins.Clear();continue}
                    $login=[regex]::Match([string]$line,'Successfully logged in NexiDe terminal \| KioskId: (?<Kiosk>[^,]+), TerminalIPAddress: (?<Address>[^,]+), PosId: (?<Pos>.+)$',[Text.RegularExpressions.RegexOptions]::IgnoreCase)
                    if($login.Success){[void]$nexiLogins.Add(($login.Groups['Kiosk'].Value.Trim()+'|'+$login.Groups['Address'].Value.Trim()+'|'+$login.Groups['Pos'].Value.Trim()));continue}
                    if([string]$line -match 'Completed initialization of NexiDe payment terminals\.'){$nexiCompleted=$true}
                }
            }
            $nexiVerified=($nexiMode -and $nexiExpected -gt 0 -and $nexiLogins.Count -ge $nexiExpected -and $nexiCompleted)
            Write-Host ('  Service restart: Verified (PID '+$new.ProcessId+')') -ForegroundColor Green
            Write-Host ('  Endpoint readback: Verified ('+$plan.Changes.Count+' URL(s))') -ForegroundColor Green
            Write-Host ('  Log check: '+$logNote) -ForegroundColor $(if($logs.Count -and -not $errors.Count){'Green'}else{'Yellow'})
            if($nexiMode){Write-Host ('  NexiDe terminal initialization: '+$(if($nexiVerified){'Verified'}else{'Not verified'})+' ('+$nexiLogins.Count+'/'+$nexiExpected+' terminal logins; completion marker '+$(if($nexiCompleted){'found'}else{'not found'})+')') -ForegroundColor $(if($nexiVerified){'Green'}else{'Yellow'})}
            if($errors.Count){throw 'Payment Service log contains error/fatal entries after restart.'}
            [pscustomobject]@{Status=$(if($logs.Count -and $startup.Count -and (-not $nexiMode -or $nexiVerified)){'Pass'}else{'Skipped'});Message=$logNote;ReturnToMenu=$false;Service=$context.Name;ServiceVersion=$paymentVersion;NexiDeTerminalInitialization=$(if($nexiMode){if($nexiVerified){'Verified'}else{'Not verified'}}else{'Not applicable'});NexiDeExpectedTerminals=$nexiExpected;NexiDeLoggedInTerminals=$nexiLogins.Count;ConfigPath=$context.Path;BackupPath=$changeResult.Backup;ChangedSettings=$plan.Changes;LogFiles=@($logs.FullName)}
        }catch{
            $message=$_.Exception.Message
            if($stopAttempted -and -not $started){try{$now=Get-CimInstance -ClassName Win32_Service -Filter ("Name='"+$context.Name.Replace("'","''")+"'") -ErrorAction Stop;if($now.State -eq 'Stopped'){$r=Invoke-CimMethod -InputObject $now -MethodName StartService -ErrorAction Stop;if($r.ReturnValue -eq 0){[void](Wait-PaymentEndpointState $context.Name 'Running');$message+=' Service recovery start verified.'}}}catch{$message+=' Service recovery requires manual verification.'}}
            throw $message
        }
    }catch{Write-Host ('  Failed: '+$_.Exception.Message) -ForegroundColor Red;[pscustomobject]@{Status='Fail';Message=$_.Exception.Message;ReturnToMenu=$false}}
}

function Test-PaymentEndpointAdministrator {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$result=Invoke-PaymentEndpointMigration
if($MenuRun){$result}else{if($result.Status -eq 'Fail'){exit 1}else{exit 0}}
