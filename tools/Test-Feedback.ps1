<#
    Checks Send feedback: a ticket goes to a stand-in desk on a local HttpListener (127.0.0.1, never the real pxd
    support) with the X-Pax and X-Pxd-App headers, the app's name and version, and the diagnostics; the ticket number
    and link come back and are remembered in feedback.json; a refusal from the desk comes back as its reason.
    On Windows the window is also drawn off-screen to feedback.png. The real settings folder is never touched.
    Run from Windows PowerShell:  powershell -STA -ExecutionPolicy Bypass -File tools\Test-Feedback.ps1 [-OutDir <folder>]
#>
param([string]$OutDir = (Join-Path ([IO.Path]::GetTempPath()) 'pss-feedback-test'))

$main = Join-Path $PSScriptRoot '..\pxdStartupScanner.ps1'
$text = [IO.File]::ReadAllText($main)
$text = $text.Substring(0, $text.LastIndexOf('Start-pxdStartupScanner -Gui'))
. ([scriptblock]::Create($text))
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$cfg = Join-Path $OutDir 'config'
if (Test-Path -LiteralPath $cfg) { Remove-Item -LiteralPath $cfg -Recurse -Force }
$env:PSS_CONFIG_DIR = $cfg
$fails = 0
function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "PASS  $Name" -ForegroundColor Green } else { Write-Host "FAIL  $Name" -ForegroundColor Red; $script:fails++ }
    if ($env:GITHUB_ACTIONS) { Write-Host "::$(if ($Ok) { 'notice' } else { 'error' }) title=feedback::$(if ($Ok) { 'PASS' } else { 'FAIL' }) $Name" }
}

$listener = $null
try {
    $port = Get-Random -Minimum 41000 -Maximum 49000
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$port/"); $listener.Start()
    $env:PXD_FEEDBACK_URL = "http://127.0.0.1:$port/api/support/tickets"
    $seen = [hashtable]::Synchronized(@{})
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
            param($listener, $seen)
            $n = 0
            while ($listener.IsListening) {
                try { $ctx = $listener.GetContext() } catch { return }
                $n++
                $seen["headers$n"] = "$($ctx.Request.Headers['X-Pax'])/$($ctx.Request.Headers['X-Pxd-App'])"
                $seen["body$n"] = (New-Object IO.StreamReader $ctx.Request.InputStream, ([Text.Encoding]::UTF8)).ReadToEnd()
                $answer = if ($n -eq 1) { $ctx.Response.StatusCode = 201; '{"number":1001,"key":"k","link":"https://pxdtek.com/support/t/1001-k"}' }
                          else { $ctx.Response.StatusCode = 429; '{"error":"Too many tickets from here today. Try again tomorrow."}' }
                $bytes = [Text.Encoding]::UTF8.GetBytes($answer)
                $ctx.Response.ContentType = 'application/json'
                $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.Close()
            }
        }).AddArgument($listener).AddArgument($seen)
    $handle = $ps.BeginInvoke()

    $sending = Start-PssFeedbackSend 0 'Self-test' 'A self-test ticket.' '' '' $true
    [void]$sending.Task.Wait(20000)
    $sent = Complete-PssFeedbackSend $sending
    Check "ticket #$($sent.Number) opened at the stand-in desk" ($sent.Number -eq 1001 -and $sent.Link -like 'https://pxdtek.com/support/t/1001-*')
    Check "headers X-Pax and X-Pxd-App ($($seen.headers1))" ($seen.headers1 -eq '1/1')
    $body = $seen.body1 | ConvertFrom-Json
    Check 'body: app, version, kind and message' ($body.app -eq 'pxd Startup Scanner' -and $body.appVersion -eq $script:PssVersion -and $body.kind -eq 'bug' -and $body.message -eq 'A self-test ticket.')
    Check "body: diagnostics included when ticked (OS reads ""$($body.os)"")" ($body.diagnostics -like "App: pxd Startup Scanner $($script:PssVersion)*" -and $body.install.Length -eq 16)
    $saved = Get-PssFeedbackSaved
    Check 'ticket remembered in feedback.json' (@($saved.Tickets).Count -eq 1 -and $saved.Tickets[0].Number -eq 1001 -and $saved.Install -eq $body.install)

    $sending = Start-PssFeedbackSend 1 '' 'Second one, no diagnostics.' 'Pat' 'pat@example.com' $false
    [void]$sending.Task.Wait(20000)
    $why = $null
    try { [void](Complete-PssFeedbackSend $sending) } catch { $why = $_.Exception.Message }
    Check "a refusal shows the desk's reason ($why)" ($why -like 'Too many tickets*')
    $body2 = $seen.body2 | ConvertFrom-Json
    Check 'body: no diagnostics when unticked, name and email sent' ($body2.diagnostics -eq '' -and $body2.name -eq 'Pat' -and $body2.email -eq 'pat@example.com' -and $body2.kind -eq 'idea')
    Check 'a refused ticket is not remembered' (@((Get-PssFeedbackSaved).Tickets).Count -eq 1)

    $env:PXD_FEEDBACK_URL = 'http://127.0.0.1:1/api/support/tickets'
    $sending = Start-PssFeedbackSend 0 '' 'Nobody is listening.' '' '' $false
    try { [void]$sending.Task.Wait(20000) } catch { }
    $why = $null
    try { [void](Complete-PssFeedbackSend $sending) } catch { $why = $_.Exception.Message }
    Check "no connection says so ($why)" ($why -like "Couldn't reach pxd support*")

    if ($IsWindows -ne $false -and [Environment]::OSVersion.Platform -eq 'Win32NT') {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        $png = Join-Path $OutDir 'feedback.png'
        Show-PssFeedback $null -Snapshot $png
        Check 'Send feedback window drawn off-screen' ((Test-Path -LiteralPath $png) -and (Get-Item -LiteralPath $png).Length -gt 5000)
    }
} catch {
    Check "unexpected: $($_.Exception.Message)" $false
} finally {
    $env:PXD_FEEDBACK_URL = $null
    if ($listener) { try { $listener.Stop(); $listener.Close() } catch { } }
}
Write-Host $(if ($fails) { "$fails check(s) failed" } else { 'All feedback checks passed' })
exit $fails
