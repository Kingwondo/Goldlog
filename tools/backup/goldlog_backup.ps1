# 골드로그 자동 백업 (Windows PowerShell 5.1 이상)
#   -Mode setup    : 비밀 키를 이 PC에만 암호화해 저장하고, 매일 자동 실행을 등록하고, 첫 백업을 함
#   -Mode backup   : 장부 전체와 새 사진을 저장 (예약 작업이 부르는 모드)
#   -Mode restore  : 고른 날짜의 백업으로 매장 하나를 되살림 (먼저 지금 상태를 백업함)
# 서버를 바꾸는 건 restore 뿐이에요. backup은 읽기만 해요.
param([ValidateSet('setup','backup','restore')][string]$Mode='backup',[string]$Root='',[string]$Url='https://yayplsnnbmfktgrxakte.supabase.co',[string]$Date='',[string]$Store='',[switch]$NoTask,[switch]$Yes)
$ErrorActionPreference='Stop'
try{[Net.ServicePointManager]::SecurityProtocol=[Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12}catch{}
Add-Type -AssemblyName System.Net.Http
if(!$Root){$Root=$PSScriptRoot}
$Data=Join-Path $Root '백업'; $Photos=Join-Path $Root '사진'; $KeyFile=Join-Path $Root 'key.dat'; $LogFile=Join-Path $Root '백업기록.txt'
$Utf8=New-Object System.Text.UTF8Encoding($false)
$Tables=[ordered]@{gn_store='id';gn_staff='user_id';gn_sdata='store_id,k';gn_req='id';gn_log='id'}
$Page=20
function Log($m){$l="$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $m";Write-Host $l;[IO.File]::AppendAllText($LogFile,$l+"`r`n",$Utf8)}
function AlertPath{Join-Path ([Environment]::GetFolderPath('Desktop')) '골드로그_백업실패.txt'}
function Get-Key{
 if(!(Test-Path -LiteralPath $KeyFile)){throw '저장된 비밀 키가 없어요. 설치 파일을 다시 실행해 주세요.'}
 $s=[IO.File]::ReadAllText($KeyFile).Trim()|ConvertTo-SecureString
 (New-Object System.Management.Automation.PSCredential('k',$s)).GetNetworkCredential().Password}
function Send($method,$path,$body,$headers){
 # 일시 오류는 3번까지 다시 시도
 for($try=1;;$try++){
  $m=New-Object System.Net.Http.HttpRequestMessage((New-Object System.Net.Http.HttpMethod($method)),($Url+$path))
  [void]$m.Headers.TryAddWithoutValidation('apikey',$script:Key)
  $ct='application/json'
  if($headers){foreach($h in $headers.Keys){if($h -eq 'Content-Type'){$ct=$headers[$h]}else{[void]$m.Headers.TryAddWithoutValidation($h,$headers[$h])}}}
  if($null -ne $body){$bytes=if($body -is [byte[]]){$body}else{$Utf8.GetBytes([string]$body)}
   $m.Content=New-Object System.Net.Http.ByteArrayContent(,[byte[]]$bytes);$m.Content.Headers.ContentType=[System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($ct)}
  try{
   $r=$script:Http.SendAsync($m).GetAwaiter().GetResult();$b=$r.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult();$code=[int]$r.StatusCode
   if($code -lt 300){$cr='';if($r.Content.Headers.Contains('Content-Range')){$cr=@($r.Content.Headers.GetValues('Content-Range'))[0]};return @{bytes=$b;range=$cr}}
   $err="HTTP $code $($method) $(($path -split '\?')[0]) $($Utf8.GetString($b))";if($code -lt 500 -and $code -ne 429){$fatal=$true}else{$fatal=$false}
  }catch{$err=$_.Exception.GetBaseException().Message;$fatal=$false}
  if($fatal -or $try -ge 3){throw $err.Substring(0,[Math]::Min(300,$err.Length))}
  Start-Sleep -Seconds (2*$try)}}
function Sha([byte[]]$b){$h=[Security.Cryptography.SHA256]::Create();try{([BitConverter]::ToString($h.ComputeHash($b))-replace '-','').ToLower()}finally{$h.Dispose()}}
function SafeName($n){[regex]::Replace($n,'[^A-Za-z0-9._-]',{param($x)'_x{0:x4}' -f [int][char]$x.Value})}
function Get-Objects($prefix){
 $off=0;while($true){$q=@{prefix=$prefix;limit=1000;offset=$off;sortBy=@{column='name';order='asc'}}|ConvertTo-Json -Compress
  $a=ConvertFrom-Json $Utf8.GetString((Send 'POST' '/storage/v1/object/list/gn-photos' $q $null).bytes);$a=@($a|ForEach-Object{$_});$a;if($a.Count -lt 1000){break};$off+=1000}}
function Backup-All{
 $stamp=Get-Date -Format 'yyyy-MM-dd_HHmmss';$tmp=Join-Path $Data "만드는중_$stamp";$dst=Join-Path $Data $stamp
 [void](New-Item -ItemType Directory -Force -Path $tmp);[void](New-Item -ItemType Directory -Force -Path $Photos)
 $man=[ordered]@{at=(Get-Date).ToString('o');tables=[ordered]@{};photos=0}
 foreach($t in $Tables.Keys){
  $off=0;$n=0;$i=0;$total=$null
  while($true){$i++
   $r=Send 'GET' "/rest/v1/${t}?select=*&order=$($Tables[$t])&limit=$Page&offset=$off" $null @{Prefer='count=exact'}
   $f="${t}_$('{0:d4}' -f $i).json";[IO.File]::WriteAllBytes((Join-Path $tmp $f),$r.bytes)
   $c=@(ConvertFrom-Json $Utf8.GetString($r.bytes)|ForEach-Object{$_}).Count;$n+=$c;$total=[int](($r.range -split '/')[-1])
   $off+=$c;if($c -eq 0 -or $off -ge $total){break}}
  if($n -ne $total){throw "$t 개수가 안 맞아요 ($n / $total)"}
  $man.tables[$t]=$n}
 if($man.tables['gn_store'] -lt 1){throw '매장이 0개로 나와요. 키나 권한을 확인해야 해요.'}
 # 사진: 새로 생기거나 바뀐 것만 받음. 서버에서 지워져도 PC 것은 안 지움
 $new=0;$all=0;$list=New-Object System.Collections.ArrayList
 foreach($d in @(Get-Objects '')){if($d.id){continue}
  $sid=$d.name;$dir=Join-Path $Photos (SafeName $sid);[void](New-Item -ItemType Directory -Force -Path $dir)
  foreach($o in @(Get-Objects "$sid")){if(!$o.id){continue};$all++
   $ver=(Sha $Utf8.GetBytes("$($o.id)|$($o.updated_at)")).Substring(0,10);$fn="$((Sha $Utf8.GetBytes($o.name)).Substring(0,32))_$ver";$fp=Join-Path $dir $fn
   if(!(Test-Path -LiteralPath $fp)){$enc=($o.name -split '/'|ForEach-Object{[Uri]::EscapeDataString($_)}) -join '/'
    $b=(Send 'GET' "/storage/v1/object/authenticated/gn-photos/$sid/$enc" $null $null).bytes
    if($o.metadata -and $o.metadata.size -and $b.Length -ne [int64]$o.metadata.size){throw "사진 크기가 안 맞아요: $($o.name)"}
    [IO.File]::WriteAllBytes("$fp.part",$b);Move-Item -LiteralPath "$fp.part" -Destination $fp -Force;$new++}
   $mime='image/jpeg';if($o.metadata -and $o.metadata.mimetype){$mime=$o.metadata.mimetype}
   [void]$list.Add([ordered]@{store=$sid;name=$o.name;file=$fn;mime=$mime})}}
 $man.photos=$all
 [IO.File]::WriteAllText((Join-Path $tmp 'photos.json'),(ConvertTo-Json @($list.ToArray()) -Compress),$Utf8)
 [IO.File]::WriteAllText((Join-Path $tmp 'manifest.json'),($man|ConvertTo-Json -Depth 5),$Utf8)
 Move-Item -LiteralPath $tmp -Destination $dst
 # 정리: 최근 30개 + 달마다 첫 백업은 계속 보관
 $dirs=@(Get-ChildItem -LiteralPath $Data -Directory|Where-Object{$_.Name -match '^\d{4}-\d\d-\d\d_\d{6}$'}|Sort-Object Name)
 $keep=@{};$dirs|Select-Object -Last 30|ForEach-Object{$keep[$_.Name]=1};$dirs|Group-Object{$_.Name.Substring(0,7)}|ForEach-Object{$keep[$_.Group[0].Name]=1}
 $dirs|Where-Object{!$keep[$_.Name]}|ForEach-Object{Remove-Item -LiteralPath $_.FullName -Recurse -Force}
 Get-ChildItem -LiteralPath $Data -Directory|Where-Object{$_.Name -match '^만드는중_\d{4}-\d\d-\d\d_\d{6}$'}|ForEach-Object{Remove-Item -LiteralPath $_.FullName -Recurse -Force}
 Log "백업 성공: 매장 $($man.tables['gn_store'])곳, 장부 $($man.tables['gn_sdata'])묶음, 사진 ${all}장 (새로 받은 것 ${new}장)"
 return $stamp}
function Read-Table($dir,$t){Get-ChildItem -LiteralPath $dir -Filter "${t}_*.json"|Sort-Object Name|ForEach-Object{ConvertFrom-Json ([IO.File]::ReadAllText($_.FullName,$Utf8))|ForEach-Object{$_}}}
function Restore-Store{
 $dirs=@(Get-ChildItem -LiteralPath $Data -Directory|Where-Object{Test-Path (Join-Path $_.FullName 'manifest.json')}|Sort-Object Name -Descending)
 if(!$dirs.Count){throw '백업이 없어요.'}
 if(!$Date){Write-Host "`n되살릴 날짜를 고르세요.";for($i=0;$i -lt [Math]::Min(40,$dirs.Count);$i++){Write-Host "  $($i+1). $($dirs[$i].Name)"};$dir=$dirs[[int](Read-Host '번호')-1]}else{$dir=@($dirs|Where-Object{$_.Name -like "$Date*"})[0]}
 if(!$dir){throw '그 날짜의 백업이 없어요.'}
 $st=@(Read-Table $dir.FullName 'gn_store')
 if(!$Store){Write-Host "`n되살릴 매장을 고르세요.";for($i=0;$i -lt $st.Count;$i++){Write-Host "  $($i+1). $($st[$i].name)"};$s=$st[[int](Read-Host '번호')-1]}else{$s=@($st|Where-Object{$_.id -eq $Store})[0]}
 if(!$s){throw '그 매장이 백업에 없어요.'}
 $live=@(ConvertFrom-Json $Utf8.GetString((Send 'GET' "/rest/v1/gn_store?select=id&id=eq.$($s.id)" $null $null).bytes)|ForEach-Object{$_})
 if(!$Yes){Write-Host "`n$($s.name) 장부를 $($dir.Name) 상태로 되돌려요. 그 뒤에 적은 내용은 지금 장부에서 사라져요. (먼저 지금 상태를 백업해요)";if((Read-Host '계속하려면 매장 이름을 그대로 적으세요') -ne $s.name){Write-Host '취소했어요.';return}}
 [void](Backup-All)
 $now=[DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
 $up=@{Prefer='resolution=merge-duplicates,return=minimal'}
 if(!$live.Count){ # 매장이 통째로 지워진 경우: 매장만 다시 만듦. 사람 계정은 새로 가입해야 함
  $row=[ordered]@{id=$s.id;name=$s.name;name_key=$s.name_key;until=$s.until;banned=$s.banned;approved=$s.approved}
  [void](Send 'POST' '/rest/v1/gn_store?on_conflict=id' (ConvertTo-Json @($row) -Compress) $up);Log "지워진 매장을 다시 만들었어요: $($s.name) (사장·직원 계정 연결은 따로 해야 해요)"}
 $n=0;foreach($r in @(Read-Table $dir.FullName 'gn_sdata'|Where-Object{$_.store_id -eq $s.id})){
  $row=[ordered]@{store_id=$s.id;k=$r.k;v=[string]$r.v;updated_at=$now}
  [void](Send 'POST' '/rest/v1/gn_sdata?on_conflict=store_id,k' (ConvertTo-Json @($row) -Compress) $up)
  $chk=@(ConvertFrom-Json $Utf8.GetString((Send 'GET' "/rest/v1/gn_sdata?select=v&store_id=eq.$($s.id)&k=eq.$([Uri]::EscapeDataString($r.k))" $null $null).bytes)|ForEach-Object{$_})
  if($chk.Count -ne 1 -or $chk[0].v -cne $r.v){throw "되살린 뒤 내용이 달라요: $($r.k)"};$n++}
 $have=@{};foreach($o in @(Get-Objects "$($s.id)")){if($o.id){$have[$o.name]=1}}
 $pn=0;foreach($p in @(ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $dir.FullName 'photos.json'),$Utf8))|ForEach-Object{$_})){
  if($p.store -ne $s.id -or $have[$p.name]){continue};$b=[IO.File]::ReadAllBytes((Join-Path (Join-Path $Photos (SafeName $p.store)) $p.file))
  $enc=($p.name -split '/'|ForEach-Object{[Uri]::EscapeDataString($_)}) -join '/'
  [void](Send 'POST' "/storage/v1/object/gn-photos/$($s.id)/$enc" $b @{'Content-Type'=$p.mime});$pn++}
 Log "되살리기 성공: $($s.name), $($dir.Name) 상태로 장부 ${n묶}음, 없어진 사진 ${pn}장"}

$script:Http=New-Object System.Net.Http.HttpClient;$script:Http.Timeout=[TimeSpan]::FromMinutes(5)
try{
 [void](New-Item -ItemType Directory -Force -Path $Data)
 if($Mode -eq 'setup'){
  Write-Host "`nSupabase의 secret 키(sb_secret_ 로 시작)를 붙여 넣고 Enter를 누르세요. 화면에는 * 로만 보여요."
  Write-Host '이 키는 이 PC의 지금 Windows 계정에서만 풀리게 암호화해 저장하고, 다른 곳에는 보내지 않아요.'
  $sec=Read-Host '키' -AsSecureString;$script:Key=(New-Object System.Management.Automation.PSCredential('k',$sec)).GetNetworkCredential().Password.Trim()
  if($script:Key -notmatch '^sb_secret_'){throw 'sb_secret_ 로 시작하는 키가 아니에요. publishable 키가 아니라 secret 키를 복사해 주세요.'}
  [void](Send 'GET' '/rest/v1/gn_store?select=id&limit=1' $null $null)
  [IO.File]::WriteAllText($KeyFile,(ConvertTo-SecureString $script:Key -AsPlainText -Force|ConvertFrom-SecureString),$Utf8)
  [void](Backup-All)
  if(!$NoTask){
   $a=New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Mode backup"
   $t=New-ScheduledTaskTrigger -Daily -At '13:00'
   $o=New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)
   [void](Register-ScheduledTask -TaskName '골드로그_자동백업' -Action $a -Trigger $t -Settings $o -Force);Log '매일 13:00 자동 백업을 등록했어요. PC가 꺼져 있었으면 켜진 뒤에 실행돼요.'}
 }else{$script:Key=Get-Key;if($Mode -eq 'backup'){[void](Backup-All)}else{Restore-Store}}
 if($Mode -ne 'restore' -and (Test-Path -LiteralPath (AlertPath))){Remove-Item -LiteralPath (AlertPath)}
 if($Mode -ne 'backup'){Write-Host "`n끝났어요. 이 창은 닫아도 돼요."}
}catch{
 $e=$_.Exception.Message;Log "실패: $e"
 if($Mode -eq 'backup'){try{[IO.File]::WriteAllText((AlertPath),"골드로그 자동 백업이 실패했어요.`r`n$(Get-Date -Format 'yyyy-MM-dd HH:mm')`r`n이유: $e`r`n이 글을 Claude에게 보여 주세요. 다음 백업이 성공하면 이 파일은 저절로 지워져요.",(New-Object System.Text.UTF8Encoding($true)))}catch{}}
 exit 1
}finally{$script:Key=$null;$script:Http.Dispose()}
