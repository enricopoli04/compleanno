# GENERATO CON IA

# PROMPT: "Generate a single PowerShell integration test script for a Node.js/Express REST API that uses
# httpOnly JWT cookies + CSRF double-submit token. It must cover: rate limiting, account lockout, timing-safe login,
# password policy, JWT_SECRET startup check, JWT hardening, cookie flags + CSRF, requireRole, auth middleware DB lookup,
# server-side admin route checks, _id based references and ownership checks on cars. For each test case print
# PASS/FAIL with the actual vs expected HTTP status code. Use shared helper functions. The API runs on localhost:3001."

param(
    [ValidateSet('Startup', 'Core', 'Policy', 'Lockout', 'RateLimit')]
    [string[]]$Section = @('Startup', 'Core'),
    [string]$AdminUsername,
    [string]$AdminPassword,
    [string]$JwtSecret   # se omesso viene letto da server\.env (solo in locale, non viene stampato)
)

$ROOT = "http://localhost:3001"
$BASE = "$ROOT/api"
$RUN  = Get-Random -Minimum 10000 -Maximum 99999
$PASS = "Sup3rSecretPw"
$script:Passed = 0
$script:Failed = 0
$script:Skipped = 0

if (-not $JwtSecret -and (Test-Path "$PSScriptRoot\server\.env")) {
    $line = Get-Content "$PSScriptRoot\server\.env" | Where-Object { $_ -match '^\s*JWT_SECRET\s*=' } | Select-Object -First 1
    if ($line) { $JwtSecret = ($line -replace '^\s*JWT_SECRET\s*=\s*', '').Trim().Trim('"').Trim("'") }
}

# ─────────────────────────────────────────────
# HELPER
# ─────────────────────────────────────────────
function New-Session { New-Object Microsoft.PowerShell.Commands.WebRequestSession }

function Get-Cookie {
    param($Session, $Name)
    $c = $Session.Cookies.GetCookies([Uri]$ROOT) | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if ($c) { return $c.Value } else { return $null }
}

function Set-Cookie {
    param($Session, $Name, $Value)
    $Session.Cookies.Add([Uri]$ROOT, (New-Object System.Net.Cookie($Name, $Value, '/', 'localhost')))
}

# Come nel test originale, ma con sessione (cookie jar) e header CSRF automatico sulle richieste che modificano dati.
function Invoke-Api {
    param($Method, $Url, $Body, $Session, [switch]$NoCsrf, $Csrf, $Bearer)
    $headers = @{ "Content-Type" = "application/json" }
    if ($Bearer) { $headers["Authorization"] = "Bearer $Bearer" }
    if ($Session -and ($Method -notin 'GET', 'HEAD', 'OPTIONS') -and -not $NoCsrf) {
        $t = if ($Csrf) { $Csrf } else { Get-Cookie $Session 'csrf' }
        if ($t) { $headers["X-CSRF-Token"] = $t }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $params = @{ Method = $Method; Uri = $Url; Headers = $headers; ErrorAction = "Stop"; UseBasicParsing = $true }
        if ($Session) { $params["WebSession"] = $Session }
        if ($null -ne $Body) { $params["Body"] = ($Body | ConvertTo-Json -Compress -Depth 5) }
        $res = Invoke-WebRequest @params
        $sw.Stop()
        return [PSCustomObject]@{ Status = [int]$res.StatusCode; Body = ($res.Content | ConvertFrom-Json); Headers = $res.Headers; Ms = $sw.ElapsedMilliseconds }
    } catch {
        $sw.Stop()
        $status = 0
        $hdrs = @{}
        if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode.value__; $hdrs = $_.Exception.Response.Headers }
        $raw = $_.ErrorDetails.Message
        try { $body = ($raw | ConvertFrom-Json) } catch { $body = $raw }
        return [PSCustomObject]@{ Status = $status; Body = $body; Headers = $hdrs; Ms = $sw.ElapsedMilliseconds }
    }
}

function Test-Case {
    param($Name, $Got, $ExpectedStatus, $ExpectedKey)
    $statusOk = $Got.Status -eq $ExpectedStatus
    $bodyOk   = if ($ExpectedKey) { ($Got.Body -and $Got.Body.PSObject.Properties.Name -contains $ExpectedKey) } else { $true }
    $icon = if ($statusOk -and $bodyOk) { "PASS" } else { "FAIL" }
    if ($icon -eq "PASS") { $script:Passed++ } else { $script:Failed++ }
    Write-Host "[$icon] $Name  (got $($Got.Status), expected $ExpectedStatus)"
    if (-not $statusOk -or -not $bodyOk) {
        Write-Host "      body: $($Got.Body | ConvertTo-Json -Compress -Depth 5)"
        if ($Got.Status -eq 429 -and $ExpectedStatus -ne 429) {
            Write-Host "      (429 inatteso: rate limit esaurito, riavvia il server e lancia una sola sezione)"
        }
    }
}

# Per le verifiche che non sono uno status HTTP (cookie, JWT, timing...)
function Test-Check {
    param($Name, [bool]$Condition, $Detail)
    $icon = if ($Condition) { "PASS" } else { "FAIL" }
    if ($Condition) { $script:Passed++ } else { $script:Failed++ }
    Write-Host "[$icon] $Name$(if ($Detail) { "  ($Detail)" })"
}

function Skip-Case {
    param($Name, $Reason)
    $script:Skipped++
    Write-Host "[SKIP] $Name  ($Reason)"
}

function ConvertTo-B64Url {
    param([byte[]]$Bytes)
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-B64Url {
    param([string]$Text)
    $s = $Text.Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) { 2 { $s += '==' } 3 { $s += '=' } }
    [Convert]::FromBase64String($s)
}

function Get-JwtPart {
    param([string]$Token, [int]$Index)
    [Text.Encoding]::UTF8.GetString((ConvertFrom-B64Url $Token.Split('.')[$Index])) | ConvertFrom-Json
}

function New-Jwt {
    param($Payload, [string]$Secret, [string]$Alg = 'HS256')
    $h = ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes((@{ alg = $Alg; typ = 'JWT' } | ConvertTo-Json -Compress)))
    $p = ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes(($Payload | ConvertTo-Json -Compress)))
    if ($Alg -eq 'none') { return "$h.$p." }
    $hmac = New-Object Security.Cryptography.HMACSHA256 (, [Text.Encoding]::UTF8.GetBytes($Secret))
    $sig = ConvertTo-B64Url ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes("$h.$p")))
    return "$h.$p.$sig"
}

function Get-SetCookieHeader {
    param($Res, $Name)
    $all = @($Res.Headers['Set-Cookie']) -join ','
    $parts = $all -split ',(?=\s*(?:token|csrf)=)'
    return ($parts | Where-Object { $_.Trim() -like "$Name=*" } | Select-Object -First 1)
}

# Crea un utente e ritorna sessione + id; lancia errore se il signup fallisce
function New-TestUser {
    param($Name, $Password = $PASS)
    $s = New-Session
    $r = Invoke-Api POST "$BASE/auth/signup" @{ username = $Name; password = $Password } -Session $s
    Test-Case "Signup valido '$Name' → 201 + user.id" $r 201 "user"
    return [PSCustomObject]@{ Name = $Name; Session = $s; Id = $r.Body.user.id }
}

function Get-FirstAdminSession {
    if (-not $AdminUsername -or -not $AdminPassword) { return $null }
    $s = New-Session
    $r = Invoke-Api POST "$BASE/auth/login" @{ username = $AdminUsername; password = $AdminPassword } -Session $s
    if ($r.Status -eq 200 -and $r.Body.user.role -eq 'admin') { return $s }
    Write-Host "  [WARN] login admin fallito o utente non admin (status $($r.Status)): test admin saltati"
    return $null
}

$ADMIN_PATHS = @(
    @{ M = 'GET';    P = '/admin/users' },
    @{ M = 'PUT';    P = '/admin/users/000000000000000000000001/attendance'; B = @{ attending = 'no' } },
    @{ M = 'DELETE'; P = '/admin/users/000000000000000000000001' },
    @{ M = 'GET';    P = '/admin/cars' },
    @{ M = 'PUT';    P = '/admin/cars/000000000000000000000001'; B = @{ seats = 3 } },
    @{ M = 'DELETE'; P = '/admin/cars/000000000000000000000001' }
)

# ─────────────────────────────────────────────
# 0. STARTUP — controllo JWT_SECRET (non richiede il server in esecuzione)
# ─────────────────────────────────────────────
if ($Section -contains 'Startup') {
    Write-Host "`n=== STARTUP: JWT_SECRET ==="
    $node = (Get-Command node -ErrorAction SilentlyContinue).Source
    if (-not $node -or -not (Test-Path "$PSScriptRoot\server\node_modules\tsx")) {
        Skip-Case "Avvio con JWT_SECRET non valido" "node o server\node_modules mancanti (npm install)"
    } else {
        $bad = @(
            @{ N = "JWT_SECRET vuoto (spazio)";       V = ' ' },
            @{ N = "JWT_SECRET troppo corto (31 car)"; V = ('a' * 31) },
            @{ N = "JWT_SECRET placeholder '<...>'";   V = '<generate-a-long-random-secret-value>' }
        )
        foreach ($c in $bad) {
            $old = $env:JWT_SECRET
            $env:JWT_SECRET = $c.V
            $out = Join-Path $env:TEMP "jwtcheck-out-$RUN.txt"
            $err = Join-Path $env:TEMP "jwtcheck-err-$RUN.txt"
            try {
                $p = Start-Process -FilePath $node -ArgumentList '--import', 'tsx', 'src/index.ts' `
                    -WorkingDirectory "$PSScriptRoot\server" -NoNewWindow -PassThru `
                    -RedirectStandardOutput $out -RedirectStandardError $err
                $null = $p.Handle   # necessario per leggere ExitCode dopo WaitForExit
                $exited = $p.WaitForExit(30000)
                if (-not $exited) { $p.Kill() }
                $text = (Get-Content $err -Raw) + (Get-Content $out -Raw)
                $ok = $exited -and $p.ExitCode -eq 1 -and $text -match 'JWT_SECRET'
                Test-Check "Avvio rifiutato: $($c.N)" $ok "exit=$(if ($exited) { $p.ExitCode } else { 'timeout' })"
            } finally {
                $env:JWT_SECRET = $old
                Remove-Item $out, $err -ErrorAction SilentlyContinue
            }
        }
    }
}

# ─────────────────────────────────────────────
# 1. CORE
# ─────────────────────────────────────────────
if ($Section -contains 'Core') {

    Write-Host "`n=== AUTH: SIGNUP / LOGIN, COOKIE E JWT ==="

    $alice = New-TestUser "alice$RUN"
    $bob   = New-TestUser "bob$RUN"
    $A = $alice.Session
    $B = $bob.Session

    $r = Invoke-Api POST "$BASE/auth/signup" @{ username = "alice$RUN"; password = $PASS } -Session (New-Session)
    Test-Case "Signup duplicato → 409" $r 409 "error"

    $r = Invoke-Api POST "$BASE/auth/signup" @{ username = @{ '$gt' = "" }; password = $PASS } -Session (New-Session)
    Test-Case "NoSQL injection su signup → 400" $r 400 "error"

    # login valido: cookie flags e contenuto JWT
    $A = New-Session
    $r = Invoke-Api POST "$BASE/auth/login" @{ username = "alice$RUN"; password = $PASS } -Session $A
    Test-Case "Login valido → 200 + user" $r 200 "user"
    Test-Check "Login: la risposta non contiene il token nel body" (-not ($r.Body.PSObject.Properties.Name -contains 'token'))
    Test-Check "Login: user.id corrisponde all'_id creato dal signup" ($r.Body.user.id -eq $alice.Id)

    $tokenHdr = Get-SetCookieHeader $r 'token'
    $csrfHdr  = Get-SetCookieHeader $r 'csrf'
    Test-Check "Cookie 'token': HttpOnly"                ($tokenHdr -match 'HttpOnly')
    Test-Check "Cookie 'token': SameSite=Strict"         ($tokenHdr -match 'SameSite=Strict')
    Test-Check "Cookie 'token': Max-Age = 7 giorni"      ($tokenHdr -match 'Max-Age=604800')
    Test-Check "Cookie 'csrf': leggibile da JS (no HttpOnly)" ($csrfHdr -and $csrfHdr -notmatch 'HttpOnly')
    Test-Check "Cookie 'csrf': SameSite=Strict, 64 hex"  ($csrfHdr -match 'SameSite=Strict' -and (Get-Cookie $A 'csrf') -match '^[0-9a-f]{64}$')

    $TOKEN = Get-Cookie $A 'token'
    $hdr = Get-JwtPart $TOKEN 0
    $pl  = Get-JwtPart $TOKEN 1
    Test-Check "JWT: algoritmo HS256"            ($hdr.alg -eq 'HS256')
    Test-Check "JWT: claim 'id' = _id utente"    ($pl.id -eq $alice.Id)
    Test-Check "JWT: scadenza di 7 giorni"       (($pl.exp - $pl.iat) -eq 604800)

    # timing-safe + anti-enumerazione
    Write-Host "`n=== LOGIN: TIMING-SAFE ==="

    $rWrong = Invoke-Api POST "$BASE/auth/login" @{ username = "alice$RUN"; password = "wrongpassword" } -Session (New-Session)
    Test-Case "Password errata → 401" $rWrong 401 "error"

    $rGhost = Invoke-Api POST "$BASE/auth/login" @{ username = "nonexistent$RUN"; password = $PASS } -Session (New-Session)
    Test-Case "Utente inesistente → 401" $rGhost 401 "error"

    Test-Check "Stessa risposta per utente inesistente e password errata" `
        (($rWrong.Body | ConvertTo-Json -Compress) -eq ($rGhost.Body | ConvertTo-Json -Compress))
    Test-Check "Utente inesistente esegue comunque bcrypt (>= 100 ms)" ($rGhost.Ms -ge 100) "inesistente=$($rGhost.Ms)ms, pw errata=$($rWrong.Ms)ms"

    $r = Invoke-Api POST "$BASE/auth/login" @{ username = @{ '$gt' = "" }; password = @{ '$gt' = "" } } -Session (New-Session)
    Test-Case "NoSQL injection su login → 400" $r 400 "error"

    # JWT hardening
    Write-Host "`n=== JWT HARDENING / AUTH MIDDLEWARE ==="

    $r = Invoke-Api GET "$BASE/event/me" -Session (New-Session)
    Test-Case "Nessun cookie → 401" $r 401 "error"

    $s = New-Session; Set-Cookie $s 'token' 'invalid.token.here'
    $r = Invoke-Api GET "$BASE/event/me" -Session $s
    Test-Case "Token non valido → 401" $r 401 "error"

    $r = Invoke-Api GET "$BASE/event/me" -Session (New-Session) -Bearer $TOKEN
    Test-Case "Token valido solo in Authorization: Bearer (no cookie) → 401" $r 401 "error"

    $r = Invoke-Api GET "$BASE/event/me" -Session $A
    Test-Case "Token valido nel cookie → 200" $r 200 "username"
    Test-Check "/event/me ritorna l'id e lo username dell'utente" ($r.Body.id -eq $alice.Id -and $r.Body.username -eq "alice$RUN")

    $s = New-Session; Set-Cookie $s 'token' (New-Jwt @{ id = $alice.Id } 'x' 'none')
    $r = Invoke-Api GET "$BASE/event/me" -Session $s
    Test-Case "JWT alg=none → 401" $r 401 "error"

    $s = New-Session; Set-Cookie $s 'token' (New-Jwt @{ id = $alice.Id; exp = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 3600) } ('x' * 40))
    $r = Invoke-Api GET "$BASE/event/me" -Session $s
    Test-Case "JWT firmato con altro secret → 401" $r 401 "error"

    $parts = $TOKEN.Split('.')
    $evilPayload = ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes((@{ id = $bob.Id } | ConvertTo-Json -Compress)))
    $s = New-Session; Set-Cookie $s 'token' "$($parts[0]).$evilPayload.$($parts[2])"
    $r = Invoke-Api GET "$BASE/event/me" -Session $s
    Test-Case "JWT con payload manomesso (id di un altro utente) → 401" $r 401 "error"

    if ($JwtSecret) {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $s = New-Session; Set-Cookie $s 'token' (New-Jwt @{ id = $alice.Id; iat = $now - 700000; exp = $now - 100000 } $JwtSecret)
        $r = Invoke-Api GET "$BASE/event/me" -Session $s
        Test-Case "JWT scaduto → 401" $r 401 "error"

        $s = New-Session; Set-Cookie $s 'token' (New-Jwt @{ username = "alice$RUN"; role = 'user'; exp = $now + 3600 } $JwtSecret)
        $r = Invoke-Api GET "$BASE/event/me" -Session $s
        Test-Case "JWT legacy basato su username (senza id) → 401" $r 401 "error"

        $s = New-Session; Set-Cookie $s 'token' (New-Jwt @{ id = $alice.Id; role = 'admin'; exp = $now + 3600 } $JwtSecret)
        $r = Invoke-Api GET "$BASE/admin/users" -Session $s
        Test-Case "JWT valido con claim role=admin ma utente 'user' nel DB → 403 (ruolo letto dal DB)" $r 403 "error"

        $ghostId = '0123456789abcdef01234567'
        $s = New-Session; Set-Cookie $s 'token' (New-Jwt @{ id = $ghostId; exp = $now + 3600 } $JwtSecret)
        $r = Invoke-Api GET "$BASE/event/me" -Session $s
        Test-Case "JWT valido ma utente inesistente nel DB → 401" $r 401 "error"
    } else {
        Skip-Case "JWT scaduto / legacy / claim role / utente inesistente" "JWT_SECRET non disponibile (usa -JwtSecret o server\.env)"
    }

    # CSRF
    Write-Host "`n=== CSRF ==="

    $r = Invoke-Api PUT "$BASE/event/note" @{ note = "ciao" } -Session $A -NoCsrf
    Test-Case "PUT senza header X-CSRF-Token → 403" $r 403 "error"

    $r = Invoke-Api PUT "$BASE/event/note" @{ note = "ciao" } -Session $A -Csrf ('0' * 64)
    Test-Case "PUT con X-CSRF-Token diverso dal cookie → 403" $r 403 "error"

    $r = Invoke-Api PUT "$BASE/event/note" @{ note = "ciao" } -Session $A -Csrf 'corto'
    Test-Case "PUT con X-CSRF-Token di lunghezza diversa → 403" $r 403 "error"

    $r = Invoke-Api PUT "$BASE/event/note" @{ note = "arrivo tardi" } -Session $A
    Test-Case "PUT con X-CSRF-Token corretto → 200" $r 200 "note"

    $r = Invoke-Api PUT "$BASE/event/note" @{ note = ("A" * 201) } -Session $A
    Test-Case "Nota > 200 caratteri → 400" $r 400 "error"

    # logout
    $L = New-Session
    $null = Invoke-Api POST "$BASE/auth/login" @{ username = "bob$RUN"; password = $PASS } -Session $L
    $r = Invoke-Api POST "$BASE/auth/logout" -Session $L -NoCsrf
    Test-Case "Logout senza CSRF → 403" $r 403 "error"
    $r = Invoke-Api POST "$BASE/auth/logout" -Session $L
    Test-Case "Logout con CSRF → 200" $r 200 "ok"
    Test-Check "Logout: cookie 'token' e 'csrf' cancellati" ((-not (Get-Cookie $L 'token')) -and (-not (Get-Cookie $L 'csrf')))
    $r = Invoke-Api GET "$BASE/event/me" -Session $L
    Test-Case "Dopo il logout /event/me → 401" $r 401 "error"

    # requireRole + admin lato server (utente normale)
    Write-Host "`n=== ADMIN: ACCESSO NON ADMIN (requireRole) ==="

    # (PowerShell non distingue maiuscole: non usare $a per i cicli, sovrascriverebbe la sessione $A)
    foreach ($ep in $ADMIN_PATHS) {
        $r = Invoke-Api $ep.M "$BASE$($ep.P)" $ep.B -Session $A
        Test-Case "Utente normale $($ep.M) $($ep.P -replace '[0-9a-f]{24}', ':id') → 403" $r 403 "error"
    }
    foreach ($ep in ($ADMIN_PATHS | Where-Object { $_.M -eq 'GET' })) {
        $r = Invoke-Api GET "$BASE$($ep.P)" -Session (New-Session)
        Test-Case "Non autenticato GET $($ep.P) → 401" $r 401 "error"
    }
    $r = Invoke-Api GET "$BASE/admin/users?role=admin" -Session $A -Bearer 'admin'
    Test-Case "Auto-dichiararsi admin via query/header → 403" $r 403 "error"

    # auto: riferimenti _id e proprietà
    Write-Host "`n=== CARS: _id E PROPRIETA' ==="

    $r = Invoke-Api PUT "$BASE/event/attendance" @{ attending = "yes" } -Session $A
    Test-Case "Alice: attendance 'yes' → 200" $r 200 "attending"
    $r = Invoke-Api PUT "$BASE/event/attendance" @{ attending = "yes" } -Session $B
    Test-Case "Bob: attendance 'yes' → 200" $r 200 "attending"
    $r = Invoke-Api PUT "$BASE/event/attendance" @{ attending = @{ '$gt' = "" } } -Session $A
    Test-Case "NoSQL injection su attendance → 400" $r 400 "error"

    $r = Invoke-Api POST "$BASE/event/cars" @{ seats = 4 } -Session $A
    Test-Case "Alice crea macchina seats=4 → 201" $r 201 "driverUsername"
    $CAR_ID = $r.Body._id
    Test-Check "La macchina ha _id e il conducente è alice" ($CAR_ID -match '^[0-9a-f]{24}$' -and $r.Body.driverUsername -eq "alice$RUN")

    $r = Invoke-Api POST "$BASE/event/cars" @{ seats = 4 } -Session $A
    Test-Case "Macchina duplicata (stesso driver) → 409" $r 409 "error"
    $r = Invoke-Api POST "$BASE/event/cars" @{ seats = 0 } -Session $B
    Test-Case "Seats = 0 → 400" $r 400 "error"
    $r = Invoke-Api POST "$BASE/event/cars" @{ seats = 21 } -Session $B
    Test-Case "Seats = 21 (> 20) → 400" $r 400 "error"

    $r = Invoke-Api DELETE "$BASE/event/cars/$CAR_ID" -Session $B
    Test-Case "Bob DELETE macchina di Alice → 404" $r 404 "error"
    $r = Invoke-Api DELETE "$BASE/event/cars/$CAR_ID" @{ driver = $alice.Id; driverUsername = "alice$RUN" } -Session $B
    Test-Case "Bob DELETE con driver spoofato nel body → 404" $r 404 "error"
    $r = Invoke-Api PUT "$BASE/event/cars/$CAR_ID" @{ seats = 9 } -Session $B
    Test-Case "Bob PUT macchina di Alice → 404" $r 404 "error"

    $r = Invoke-Api GET "$BASE/event/cars" -Session $A
    $car = $r.Body | Where-Object { $_._id -eq $CAR_ID }
    Test-Check "La macchina di Alice è intatta (seats=4)" ($car -and $car.seats -eq 4)

    $r = Invoke-Api POST "$BASE/event/cars/$CAR_ID/join" -Session $B
    Test-Case "Bob JOIN macchina di Alice → 200" $r 200 "passengers"
    Test-Check "I passeggeri sono risolti dagli _id (username di bob)" ($r.Body.passengers -contains "bob$RUN")
    $r = Invoke-Api PUT "$BASE/event/cars/$CAR_ID" @{ seats = 4 } -Session $A
    Test-Case "Alice PUT seats = 4 con 1 passeggero → 200" $r 200 "seats"
    $r = Invoke-Api PUT "$BASE/event/cars/$CAR_ID" @{ seats = 0 } -Session $A
    Test-Case "Alice PUT seats = 0 → 400" $r 400 "error"
    $r = Invoke-Api POST "$BASE/event/cars/$CAR_ID/leave" -Session $B
    Test-Case "Bob LEAVE → 200" $r 200 "passengers"

    foreach ($m in @(@('DELETE', "event/cars/notanid"), @('POST', "event/cars/notanid/join"), @('POST', "event/cars/notanid/leave"), @('PUT', "event/cars/notanid"))) {
        $r = Invoke-Api $m[0] "$BASE/$($m[1])" @{ seats = 4 } -Session $A
        Test-Case "$($m[0]) /$($m[1]) con ID non valido → 400" $r 400 "error"
    }
    $r = Invoke-Api DELETE "$BASE/event/cars/%7B%22%24ne%22%3Anull%7D" -Session $A
    Test-Case "DELETE car con id = JSON/operatore NoSQL → 400" $r 400 "error"

    # admin (opzionale)
    Write-Host "`n=== ADMIN: OPERAZIONI (richiede -AdminUsername/-AdminPassword) ==="
    $ADM = Get-FirstAdminSession
    if (-not $ADM) {
        Skip-Case "Test admin" "credenziali admin non fornite o non valide"
    } else {
        $r = Invoke-Api GET "$BASE/admin/users" -Session $ADM
        Test-Case "Admin GET /admin/users → 200" $r 200
        $me = Invoke-Api GET "$BASE/event/me" -Session $ADM

        $r = Invoke-Api DELETE "$BASE/admin/users/$($me.Body.id)" -Session $ADM
        Test-Case "Admin non può eliminare se stesso → 400" $r 400 "error"
        $r = Invoke-Api DELETE "$BASE/admin/users/notanid" -Session $ADM
        Test-Case "Admin DELETE user ID non valido → 400" $r 400 "error"
        $r = Invoke-Api PUT "$BASE/admin/cars/notanid" @{ seats = 4 } -Session $ADM
        Test-Case "Admin PUT car ID non valido → 400" $r 400 "error"
        $r = Invoke-Api DELETE "$BASE/admin/users/000000000000000000000001" -Session $ADM
        Test-Case "Admin DELETE user inesistente → 404" $r 404 "error"
        $r = Invoke-Api PUT "$BASE/admin/cars/$CAR_ID" @{ seats = 0 } -Session $ADM
        Test-Case "Admin PUT car seats = 0 → 400" $r 400 "error"
        $r = Invoke-Api PUT "$BASE/admin/cars/$CAR_ID" @{ seats = 6 } -Session $ADM
        Test-Case "Admin PUT car di un altro utente → 200" $r 200 "seats"
        $r = Invoke-Api PUT "$BASE/admin/users/$($bob.Id)/attendance" @{ attending = 'maybe' } -Session $ADM
        Test-Case "Admin attendance valore non valido → 400" $r 400 "error"
        $r = Invoke-Api DELETE "$BASE/admin/cars/$CAR_ID" -Session $ADM
        Test-Case "Admin DELETE car di un altro utente → 200" $r 200
        $r = Invoke-Api GET "$BASE/event/cars" -Session $A
        Test-Check "La macchina non esiste più" (-not ($r.Body | Where-Object { $_._id -eq $CAR_ID }))

        # lookup DB nel middleware auth: utente eliminato con cookie ancora valido
        $r = Invoke-Api DELETE "$BASE/admin/users/$($bob.Id)" -Session $ADM
        Test-Case "Admin DELETE utente bob → 200" $r 200
        $r = Invoke-Api GET "$BASE/event/me" -Session $B
        Test-Case "Cookie di un utente eliminato → 401 (lookup su DB)" $r 401 "error"
        Test-Check "Cookie ripuliti dal server per l'utente eliminato" ((-not (Get-Cookie $B 'token')))

        $r = Invoke-Api DELETE "$BASE/admin/users/$($alice.Id)" -Session $ADM
        Test-Case "Cleanup: admin DELETE utente alice → 200" $r 200
    }
}

# ─────────────────────────────────────────────
# 2. PASSWORD POLICY  (8 richieste fallite: lancia da sola)
# ─────────────────────────────────────────────
if ($Section -contains 'Policy') {
    Write-Host "`n=== PASSWORD POLICY ==="
    $u = "pol$RUN"
    $cases = @(
        @{ N = "Password < 10 caratteri";                U = $u; P = "Ab1defgh" },
        @{ N = "Password senza minuscole";               U = $u; P = "ABCDEFGHI12345" },
        @{ N = "Password senza maiuscole";               U = $u; P = "abcdefghi12345" },
        @{ N = "Password senza numeri";                  U = $u; P = "Abcdefghilmnop" },
        @{ N = "Password contiene lo username";          U = $u; P = "xx$($u.ToUpper())xxAb1" },
        @{ N = "Password > 72 byte (limite bcrypt)";     U = $u; P = ("Aa1" + ("x" * 70)) },
        @{ N = "Password > 72 byte (multibyte)";         U = $u; P = ("Aa1" + ("é" * 36)) },
        @{ N = "Username troppo corto (< 3)";            U = "ab"; P = $PASS }
    )
    foreach ($c in $cases) {
        $r = Invoke-Api POST "$BASE/auth/signup" @{ username = $c.U; password = $c.P } -Session (New-Session)
        Test-Case "$($c.N) → 400" $r 400 "error"
    }
    $r = Invoke-Api POST "$BASE/auth/signup" @{ username = $u; password = ("Aa1" + ("x" * 69)) } -Session (New-Session)
    Test-Case "Password valida di esattamente 72 byte → 201" $r 201 "user"
    Write-Host "  (utente '$u' creato: rimuovilo dal pannello admin se serve)"
}

# ─────────────────────────────────────────────
# 3. LOCKOUT  (6 richieste fallite: lancia da sola)
# ─────────────────────────────────────────────
if ($Section -contains 'Lockout') {
    Write-Host "`n=== LOCKOUT ACCOUNT ==="
    $lk = New-TestUser "lock$RUN"
    for ($i = 1; $i -le 5; $i++) {
        $r = Invoke-Api POST "$BASE/auth/login" @{ username = "lock$RUN"; password = "wrongpassword$i" } -Session (New-Session)
        Test-Case "Password errata #$i → 401" $r 401 "error"
    }
    $s = New-Session
    $r = Invoke-Api POST "$BASE/auth/login" @{ username = "lock$RUN"; password = $PASS } -Session $s
    Test-Case "Dopo 5 errori la password CORRETTA è rifiutata → 429" $r 429 "error"
    Test-Check "Messaggio di blocco temporaneo" ($r.Body.error -match 'bloccato')
    Test-Check "Nessun cookie di sessione emesso mentre è bloccato" (-not (Get-Cookie $s 'token'))
    Write-Host "  (l'utente 'lock$RUN' resta bloccato per 15 minuti)"
}

# ─────────────────────────────────────────────
# 4. RATE LIMIT  (esaurisce il budget: lancia da sola; il tuo IP resta bloccato 15 minuti)
# ─────────────────────────────────────────────
if ($Section -contains 'RateLimit') {
    Write-Host "`n=== RATE LIMIT: LOGIN (10 fallimenti / 15 min) ==="
    for ($i = 1; $i -le 10; $i++) {
        $r = Invoke-Api POST "$BASE/auth/login" @{ username = "ghost$RUN"; password = "x" } -Session (New-Session)
        Test-Case "Login fallito #$i → 401" $r 401 "error"
    }
    $r = Invoke-Api POST "$BASE/auth/login" @{ username = "ghost$RUN"; password = "x" } -Session (New-Session)
    Test-Case "11° tentativo fallito → 429" $r 429 "error"
    Test-Check "Header standard RateLimit presenti" ([bool]($r.Headers['RateLimit'] -or $r.Headers['RateLimit-Policy']))
    Test-Check "Header legacy X-RateLimit-* assenti" (-not $r.Headers['X-RateLimit-Limit'])
    $r = Invoke-Api POST "$BASE/auth/signup" @{ username = "rl$RUN"; password = $PASS } -Session (New-Session)
    Test-Case "Il budget è condiviso con /signup → 429" $r 429 "error"

    Write-Host "`n=== RATE LIMIT: API (100 richieste / 15 min) ==="
    $hit = 0
    for ($i = 1; $i -le 110; $i++) {
        $r = Invoke-Api GET "$BASE/health"
        if ($r.Status -eq 429) { $hit = $i; break }
    }
    Test-Check "Le rotte /api rispondono 429 entro 101 richieste" ($hit -gt 0 -and $hit -le 101) "429 alla richiesta #$hit"
    Test-Case "Messaggio 'Troppe richieste'" $r 429 "error"
}

Write-Host "`n=== FINE: $script:Passed PASS, $script:Failed FAIL, $script:Skipped SKIP ==="
if ($script:Failed -gt 0) { exit 1 }
