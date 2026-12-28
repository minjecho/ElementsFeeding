param(
    [ValidateSet("help", "check", "channels", "sync", "send", "archive")]
    [string]$Action = "help",
    [string]$ConfigPath = ".discord.local.json",
    [string]$GuildId = "",
    [string]$ChannelId = "",
    [string]$ChannelName = "",
    [ValidateRange(1, 100)]
    [int]$Limit = 50,
    [string]$After = "",
    [string]$Since = "",
    [string]$Until = "",
    [string]$OutputDir = "docs/discord",
    [string]$Message = "",
    [string]$MessageFile = "",
    [string]$AttachFile = "",
    [switch]$NoAttachments,
    [switch]$Force
)

$ErrorActionPreference = "Stop"

try {
    Add-Type -AssemblyName System.Net.Http
} catch {
    Write-Error "Failed to load System.Net.Http assembly. .NET Framework 4.5+ is required."
    exit 1
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$Script:ApiBase = "https://discord.com/api/v10"
$Script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Script:UserAgent = "DiscordBot (https://antigravity.google, 1.0)"
$Script:PlaceholderToken = "PUT_YOUR_DISCORD_BOT_TOKEN_HERE"
$Script:MaxChunkLength = 1900

function Write-Usage {
    @"
Discord Sync Tool for Antigravity (Windows PowerShell 5.1)

Actions:
  help      Show this usage message.
  check     Verify bot token and list connected Discord servers.
  channels  List text, announcement, forum channels and active threads.
  sync      Download messages and attachments into OutputDir (with .gdignore).
  archive   Archive all channels & threads in a KST date range to Markdown files.
  send      Send a message (auto-chunked) and/or attach a local file.

Examples:
  powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action check
  powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action channels
  powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action sync -ChannelName "planning" -Limit 50
  powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action sync -ChannelId "123456789012345678" -After "987654321098765432"
  powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action archive -Since "2026-12-24" -Until "2026-12-26" -OutputDir "docs/discord/2026-12-24_2026-12-26"
  powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action send -ChannelName "planning" -MessageFile "docs/discord/outbox.md"
  powershell -NoProfile -ExecutionPolicy Bypass -File .agents/skills/discord-sync/scripts/discord_tool.ps1 -Action send -ChannelName "planning" -Message "Summary attached" -AttachFile "image/sample.png"

Config:
  Copy .discord.example.json to .discord.local.json and set "bot_token".
  Optionally set env var DISCORD_BOT_TOKEN instead.
"@ | Write-Host
}

function Write-Utf8LfFile {
    param(
        [string]$Path,
        [string]$Content
    )
    $normalized = $Content -replace "\r\n", "`n"
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $normalized, $Script:Utf8NoBom)
}

function Resolve-FullPath {
    param([string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return $Path
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function Sanitize-FileName {
    param([string]$Name)
    $cleaned = $Name -replace '[\\/:*?"<>|\s]+', '_'
    $cleaned = $cleaned.Trim('_')
    if ([string]::IsNullOrWhiteSpace($cleaned)) {
        return "item"
    }
    return $cleaned
}

function Get-UniqueAttachmentFileName {
    param(
        [string]$MessageId,
        [string]$OriginalName,
        [hashtable]$SeenNames
    )
    $sanitized = Sanitize-FileName -Name $OriginalName
    $key = $sanitized.ToLowerInvariant()
    if (-not $SeenNames.ContainsKey($key)) {
        $SeenNames[$key] = 1
        return "${MessageId}_$sanitized"
    }
    $SeenNames[$key] = [int]$SeenNames[$key] + 1
    $idx = $SeenNames[$key]
    $ext = [System.IO.Path]::GetExtension($sanitized)
    $base = [System.IO.Path]::GetFileNameWithoutExtension($sanitized)
    if ([string]::IsNullOrEmpty($base)) {
        $base = "file"
    }
    return "${MessageId}_${base}_${idx}${ext}"
}

function Test-IsImageFileName {
    param([string]$Name)
    $ext = ([System.IO.Path]::GetExtension($Name)).ToLowerInvariant()
    return ($ext -in ".png", ".jpg", ".jpeg", ".webp", ".gif")
}

function Parse-KstTimestamp {
    param([string]$IsoTimestamp)
    return [DateTimeOffset]::Parse($IsoTimestamp, [System.Globalization.CultureInfo]::InvariantCulture).ToOffset([TimeSpan]::FromHours(9))
}

function Ensure-GdIgnore {
    param([string]$DirPath)
    if (-not (Test-Path -LiteralPath $DirPath)) {
        New-Item -ItemType Directory -Path $DirPath -Force | Out-Null
    }
    $gdignorePath = Join-Path $DirPath ".gdignore"
    if (-not (Test-Path -LiteralPath $gdignorePath)) {
        Write-Utf8LfFile -Path $gdignorePath -Content ""
    }
}

function Get-DiscordConfig {
    $token = $env:DISCORD_BOT_TOKEN
    $cfgGuildId = ""
    $cfgDefaultChannel = ""

    $fullConfigPath = Resolve-FullPath -Path $ConfigPath
    if (Test-Path -LiteralPath $fullConfigPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($fullConfigPath, [System.Text.Encoding]::UTF8)
            $json = $raw | ConvertFrom-Json
            if ([string]::IsNullOrWhiteSpace($token) -and $json.bot_token) {
                $token = [string]$json.bot_token
            }
            if ($json.guild_id) {
                $cfgGuildId = [string]$json.guild_id
            }
            if ($json.default_channel) {
                $cfgDefaultChannel = [string]$json.default_channel
            }
        } catch {
            Write-Host "ERROR: Failed to parse config file at '$fullConfigPath': $($_.Exception.Message)"
            exit 2
        }
    }

    if ([string]::IsNullOrWhiteSpace($token) -or $token.Trim() -eq $Script:PlaceholderToken) {
        Write-Host "ERROR: Discord bot token is not configured."
        Write-Host "Setup:"
        Write-Host "  1. Copy '.discord.example.json' to '.discord.local.json' in the workspace root."
        Write-Host "  2. Set 'bot_token' to your Discord Bot Token (or set env var DISCORD_BOT_TOKEN)."
        Write-Host "  3. Ensure 'Message Content Intent' is enabled in Discord Developer Portal -> Bot."
        exit 2
    }

    return [PSCustomObject]@{
        BotToken       = $token.Trim()
        GuildId        = $cfgGuildId.Trim()
        DefaultChannel = $cfgDefaultChannel.Trim()
    }
}

function New-DiscordHttpClient {
    param([string]$BotToken)
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    $client.DefaultRequestHeaders.Add("Authorization", "Bot $BotToken")
    $client.DefaultRequestHeaders.Add("User-Agent", $Script:UserAgent)
    return $client
}

function Format-DiscordErrorHint {
    param(
        [int]$StatusCode,
        [string]$DiscordCode
    )
    if ($StatusCode -eq 401) {
        return "Hint: Check that 'bot_token' in .discord.local.json is valid and has not been reset."
    }
    if ($StatusCode -eq 403) {
        if ($DiscordCode -eq "50001") {
            return "Hint: Missing Access (50001). Invite the bot to the server and grant 'View Channels' permission on this channel."
        }
        if ($DiscordCode -eq "50013") {
            return "Hint: Missing Permissions (50013). Grant 'View Channels', 'Read Message History', 'Send Messages', and 'Attach Files'."
        }
        if ($DiscordCode -eq "1010") {
            return "Hint: Blocked by User-Agent policy (1010)."
        }
        return "Hint: Verify bot permissions (View Channels, Read Message History, Send Messages, Attach Files)."
    }
    if ($StatusCode -eq 404) {
        return "Hint: Guild or channel ID was not found, or the bot cannot see it."
    }
    return ""
}

function Invoke-DiscordApi {
    param(
        [System.Net.Http.HttpClient]$Client,
        [string]$Method,
        [string]$Path,
        [System.Net.Http.HttpContent]$Content = $null,
        [switch]$IsRetry
    )
    $url = "$($Script:ApiBase)$Path"
    $httpMethod = New-Object System.Net.Http.HttpMethod($Method)
    $request = New-Object System.Net.Http.HttpRequestMessage($httpMethod, $url)
    if ($null -ne $Content) {
        $request.Content = $Content
    }

    try {
        $response = $Client.SendAsync($request).GetAwaiter().GetResult()
    } catch {
        throw "Network error calling $Method $Path : $($_.Exception.Message)"
    }

    $statusCode = [int]$response.StatusCode
    $respBytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    $respText = ""
    if ($respBytes -and $respBytes.Length -gt 0) {
        $respText = [System.Text.Encoding]::UTF8.GetString($respBytes)
    }

    if ($statusCode -eq 429 -and -not $IsRetry) {
        $retrySeconds = 2.0
        if ($respText) {
            try {
                $rateObj = $respText | ConvertFrom-Json
                if ($rateObj.retry_after) {
                    $retrySeconds = [double]$rateObj.retry_after
                }
            } catch {}
        } elseif ($response.Headers.Contains("Retry-After")) {
            $headerVals = $response.Headers.GetValues("Retry-After")
            foreach ($hv in $headerVals) {
                $parsed = 0.0
                if ([double]::TryParse($hv, [ref]$parsed)) {
                    $retrySeconds = $parsed
                    break
                }
            }
        }
        $sleepMs = [int][Math]::Min([Math]::Ceiling($retrySeconds * 1000) + 150, 10000)
        Write-Host "Rate limited (HTTP 429). Retrying in ${sleepMs}ms..."
        Start-Sleep -Milliseconds $sleepMs
        return Invoke-DiscordApi -Client $Client -Method $Method -Path $Path -Content $Content -IsRetry
    }

    if (-not $response.IsSuccessStatusCode) {
        $discordCode = ""
        $discordMsg = $respText
        if ($respText) {
            try {
                $errObj = $respText | ConvertFrom-Json
                if ($null -ne $errObj.code) {
                    $discordCode = [string]$errObj.code
                }
                if ($errObj.message) {
                    $discordMsg = [string]$errObj.message
                }
            } catch {}
        }
        $hint = Format-DiscordErrorHint -StatusCode $statusCode -DiscordCode $discordCode
        $codeSuffix = if ($discordCode) { " [code=$discordCode]" } else { "" }
        $msg = "Discord API error HTTP $statusCode$codeSuffix on $Method $Path : $discordMsg"
        if ($hint) {
            $msg = "$msg`n$hint"
        }
        throw $msg
    }

    if ([string]::IsNullOrWhiteSpace($respText)) {
        return $null
    }
    return ($respText | ConvertFrom-Json)
}

function Resolve-GuildId {
    param(
        [System.Net.Http.HttpClient]$Client,
        [string]$ExplicitGuildId,
        [string]$ConfigGuildId
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitGuildId)) {
        return $ExplicitGuildId.Trim()
    }
    if (-not [string]::IsNullOrWhiteSpace($ConfigGuildId)) {
        return $ConfigGuildId.Trim()
    }

    $guilds = @(Invoke-DiscordApi -Client $Client -Method "GET" -Path "/users/@me/guilds")
    if ($guilds.Count -eq 1) {
        return [string]$guilds[0].id
    }
    if ($guilds.Count -eq 0) {
        throw "Bot is not connected to any Discord server. Invite the bot using OAuth2 URL Generator first."
    }

    $lines = @("Bot is connected to multiple servers. Specify -GuildId or set 'guild_id' in .discord.local.json:")
    foreach ($g in $guilds) {
        $lines += "  - $($g.id) : $($g.name)"
    }
    throw ($lines -join "`n")
}

function Get-GuildChannelsAndThreads {
    param(
        [System.Net.Http.HttpClient]$Client,
        [string]$ResolvedGuildId
    )
    $channels = @(Invoke-DiscordApi -Client $Client -Method "GET" -Path "/guilds/$ResolvedGuildId/channels")
    $threads = @()
    try {
        $threadResp = Invoke-DiscordApi -Client $Client -Method "GET" -Path "/guilds/$ResolvedGuildId/threads/active"
        if ($threadResp -and $threadResp.threads) {
            $threads = @($threadResp.threads)
        }
    } catch {
        # Ignore thread listing failure if permissions omit thread history
    }
    return [PSCustomObject]@{
        Channels = $channels
        Threads  = $threads
    }
}

function Get-ChannelTypeName {
    param([int]$Type)
    switch ($Type) {
        0  { return "text" }
        5  { return "announcement" }
        10 { return "news_thread" }
        11 { return "public_thread" }
        12 { return "private_thread" }
        15 { return "forum" }
        default { return "type_$Type" }
    }
}

function Resolve-Channel {
    param(
        [System.Net.Http.HttpClient]$Client,
        [string]$ExplicitChannelId,
        [string]$ExplicitChannelName,
        [string]$ConfigDefaultChannel,
        [string]$ExplicitGuildId,
        [string]$ConfigGuildId
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitChannelId)) {
        $cid = $ExplicitChannelId.Trim()
        return Invoke-DiscordApi -Client $Client -Method "GET" -Path "/channels/$cid"
    }

    $target = if (-not [string]::IsNullOrWhiteSpace($ExplicitChannelName)) {
        $ExplicitChannelName.Trim()
    } else {
        $ConfigDefaultChannel.Trim()
    }

    if ([string]::IsNullOrWhiteSpace($target)) {
        throw "No channel specified. Use -ChannelName, -ChannelId, or set 'default_channel' in .discord.local.json."
    }

    $normalizedTarget = $target.TrimStart('#')
    $gid = Resolve-GuildId -Client $Client -ExplicitGuildId $ExplicitGuildId -ConfigGuildId $ConfigGuildId
    $listing = Get-GuildChannelsAndThreads -Client $Client -ResolvedGuildId $gid
    $candidates = @()
    $candidates += $listing.Channels | Where-Object { $_.type -in 0, 5, 15 }
    $candidates += $listing.Threads | Where-Object { $_.type -in 10, 11, 12 }

    $match = $candidates | Where-Object { [string]$_.id -eq $normalizedTarget } | Select-Object -First 1
    if ($null -eq $match) {
        $match = $candidates | Where-Object { ([string]$_.name).ToLowerInvariant() -eq $normalizedTarget.ToLowerInvariant() } | Select-Object -First 1
    }

    if ($null -eq $match) {
        throw "Channel '$target' not found in guild $gid. Run with -Action channels to see available channels."
    }
    return $match
}

function Split-DiscordMessage {
    param(
        [string]$Text,
        [int]$MaxLength = 1900
    )
    $normalized = ($Text -replace "\r\n", "`n").TrimEnd()
    if ([string]::IsNullOrEmpty($normalized)) {
        return @()
    }
    if ($normalized.Length -le $MaxLength) {
        return @($normalized)
    }

    $lines = $normalized -split "`n"
    $chunks = New-Object System.Collections.Generic.List[string]
    $current = New-Object System.Text.StringBuilder
    $inFence = $false
    $fenceClose = '```'
    $fenceHeader = $fenceClose

    foreach ($line in $lines) {
        $piece = $line
        while ($piece.Length -gt $MaxLength) {
            if ($current.Length -gt 0) {
                $chunkText = $current.ToString()
                if ($inFence) {
                    $chunkText += "`n$fenceClose"
                }
                $chunks.Add($chunkText)
                $null = $current.Clear()
                if ($inFence) {
                    $null = $current.AppendLine($fenceHeader)
                }
            }
            $take = $MaxLength - 20
            $slice = $piece.Substring(0, $take)
            $piece = $piece.Substring($take)
            $null = $current.Append($slice)
            $chunkText = $current.ToString()
            if ($inFence) {
                $chunkText += "`n$fenceClose"
            }
            $chunks.Add($chunkText)
            $null = $current.Clear()
            if ($inFence) {
                $null = $current.AppendLine($fenceHeader)
            }
        }

        $projected = if ($current.Length -eq 0) { $piece.Length } else { $current.Length + 1 + $piece.Length }
        $reserve = if ($inFence) { 4 } else { 0 }

        if ($current.Length -gt 0 -and ($projected + $reserve) -gt $MaxLength) {
            $chunkText = $current.ToString()
            if ($inFence) {
                $chunkText += "`n$fenceClose"
            }
            $chunks.Add($chunkText)
            $null = $current.Clear()
            if ($inFence) {
                $null = $current.AppendLine($fenceHeader)
            }
        }

        if ($current.Length -gt 0) {
            $null = $current.Append("`n")
        }
        $null = $current.Append($piece)

        if ($piece.TrimStart().StartsWith('```')) {
            if ($inFence) {
                $inFence = $false
                $fenceHeader = '```'
            } else {
                $inFence = $true
                $fenceHeader = $piece.TrimStart()
            }
        }
    }

    if ($current.Length -gt 0) {
        $chunks.Add($current.ToString())
    }
    return $chunks.ToArray()
}

if ($Action -eq "help") {
    Write-Usage
    exit 0
}

$config = Get-DiscordConfig
$client = New-DiscordHttpClient -BotToken $config.BotToken

try {
    switch ($Action) {
        "check" {
            $me = Invoke-DiscordApi -Client $client -Method "GET" -Path "/users/@me"
            $guilds = @(Invoke-DiscordApi -Client $client -Method "GET" -Path "/users/@me/guilds")
            Write-Host "OK: Connected as $($me.username) (ID: $($me.id))"
            Write-Host "Servers ($($guilds.Count)):"
            foreach ($g in $guilds) {
                Write-Host "  - $($g.id) | $($g.name)"
            }
            if ($guilds.Count -eq 0) {
                Write-Host "WARNING: The bot is not in any server yet. Invite it via OAuth2 URL Generator."
            }
        }

        "channels" {
            $gid = Resolve-GuildId -Client $client -ExplicitGuildId $GuildId -ConfigGuildId $config.GuildId
            $listing = Get-GuildChannelsAndThreads -Client $client -ResolvedGuildId $gid
            $visible = @()
            $visible += $listing.Channels | Where-Object { $_.type -in 0, 5, 15 } | Sort-Object position, name
            $visible += $listing.Threads | Where-Object { $_.type -in 10, 11, 12 } | Sort-Object name

            Write-Host "Guild ID: $gid"
            Write-Host "Channels & Active Threads ($($visible.Count)):"
            foreach ($ch in $visible) {
                $typeName = Get-ChannelTypeName -Type ([int]$ch.type)
                $topic = if ($ch.topic) { " | $($ch.topic -replace '\r?\n', ' ')" } else { "" }
                Write-Host "  - $($ch.id) | [$typeName] #$($ch.name)$topic"
            }
        }

        "sync" {
            $channel = Resolve-Channel -Client $client `
                -ExplicitChannelId $ChannelId `
                -ExplicitChannelName $ChannelName `
                -ConfigDefaultChannel $config.DefaultChannel `
                -ExplicitGuildId $GuildId `
                -ConfigGuildId $config.GuildId

            $cid = [string]$channel.id
            $cname = if ($channel.name) { [string]$channel.name } else { $cid }
            $query = "/channels/$cid/messages?limit=$Limit"
            if (-not [string]::IsNullOrWhiteSpace($After)) {
                $query += "&after=$($After.Trim())"
            }

            $rawMessages = @(Invoke-DiscordApi -Client $client -Method "GET" -Path $query)
            $messages = @($rawMessages | Sort-Object { [uint64]$_.id })

            $outRoot = Resolve-FullPath -Path $OutputDir
            if (-not (Test-Path -LiteralPath $outRoot)) {
                New-Item -ItemType Directory -Path $outRoot -Force | Out-Null
            }
            $gdignorePath = Join-Path $outRoot ".gdignore"
            if (-not (Test-Path -LiteralPath $gdignorePath)) {
                Write-Utf8LfFile -Path $gdignorePath -Content ""
            }

            $safeFolder = "$(Sanitize-FileName -Name $cname)_$cid"
            $channelDir = Join-Path $outRoot $safeFolder
            $attachDir = Join-Path $channelDir "attachments"
            if (-not (Test-Path -LiteralPath $channelDir)) {
                New-Item -ItemType Directory -Path $channelDir -Force | Out-Null
            }
            if (-not $NoAttachments -and -not (Test-Path -LiteralPath $attachDir)) {
                New-Item -ItemType Directory -Path $attachDir -Force | Out-Null
            }

            $dlClient = New-Object System.Net.Http.HttpClient
            $dlClient.Timeout = [TimeSpan]::FromSeconds(60)
            $dlClient.DefaultRequestHeaders.Add("User-Agent", $Script:UserAgent)

            $downloadedCount = 0
            $records = New-Object System.Collections.Generic.List[object]
            $md = New-Object System.Text.StringBuilder
            $null = $md.AppendLine("# Discord Channel: #$cname")
            $null = $md.AppendLine("")
            $null = $md.AppendLine("- Channel ID: ``$cid``")
            $null = $md.AppendLine("- Synced At: ``$([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))``")
            $null = $md.AppendLine("- Message Count: $($messages.Count)")
            $null = $md.AppendLine("")

            $nonBotCount = 0
            $emptyNonBotCount = 0

            try {
                foreach ($m in $messages) {
                    $mid = [string]$m.id
                    $authorName = if ($m.author -and $m.author.global_name) {
                        [string]$m.author.global_name
                    } elseif ($m.author -and $m.author.username) {
                        [string]$m.author.username
                    } else {
                        "unknown"
                    }
                    $isBot = [bool]($m.author -and $m.author.bot)
                    $content = if ($null -ne $m.content) { [string]$m.content } else { "" }
                    $timestamp = if ($m.timestamp) { [string]$m.timestamp } else { "" }
                    $attList = @()
                    if ($m.attachments) {
                        $attList = @($m.attachments)
                    }
                    $embedList = @()
                    if ($m.embeds) {
                        $embedList = @($m.embeds)
                    }

                    if (-not $isBot) {
                        $nonBotCount++
                        if ([string]::IsNullOrWhiteSpace($content) -and $attList.Count -eq 0 -and $embedList.Count -eq 0) {
                            $emptyNonBotCount++
                        }
                    }

                    $savedAttachments = New-Object System.Collections.Generic.List[object]
                    $seenNames = @{}
                    foreach ($att in $attList) {
                        $origName = if ($att.filename) { [string]$att.filename } else { "file" }
                        $safeName = Get-UniqueAttachmentFileName -MessageId $mid -OriginalName $origName -SeenNames $seenNames
                        $localPath = Join-Path $attachDir $safeName
                        $relPath = "attachments/$safeName"
                        $savedFlag = $false

                        if (-not $NoAttachments -and $att.url) {
                            if ($Force -or -not (Test-Path -LiteralPath $localPath)) {
                                try {
                                    $bytes = $dlClient.GetByteArrayAsync([string]$att.url).GetAwaiter().GetResult()
                                    [System.IO.File]::WriteAllBytes($localPath, $bytes)
                                    $downloadedCount++
                                    $savedFlag = $true
                                } catch {
                                    Write-Host "WARNING: Failed to download attachment '$origName' ($mid): $($_.Exception.Message)"
                                }
                            } else {
                                $savedFlag = $true
                            }
                        }

                        $savedAttachments.Add([PSCustomObject]@{
                            id           = [string]$att.id
                            filename     = $origName
                            content_type = [string]$att.content_type
                            size         = $att.size
                            url          = [string]$att.url
                            saved_path   = if ($savedFlag) { $relPath } else { "" }
                        })
                    }

                    $embedRecords = New-Object System.Collections.Generic.List[object]
                    foreach ($em in $embedList) {
                        $embedRecords.Add([PSCustomObject]@{
                            title       = if ($em.title) { [string]$em.title } else { "" }
                            description = if ($em.description) { [string]$em.description } else { "" }
                            url         = if ($em.url) { [string]$em.url } else { "" }
                        })
                    }

                    $records.Add([PSCustomObject]@{
                        id          = $mid
                        timestamp   = $timestamp
                        author      = $authorName
                        is_bot      = $isBot
                        content     = $content
                        attachments = $savedAttachments.ToArray()
                        embeds      = $embedRecords.ToArray()
                    })

                    $botTag = if ($isBot) { " [BOT]" } else { "" }
                    $null = $md.AppendLine("## $authorName$botTag - $timestamp")
                    $null = $md.AppendLine("- Message ID: ``$mid``")
                    if (-not [string]::IsNullOrWhiteSpace($content)) {
                        $null = $md.AppendLine("")
                        $null = $md.AppendLine(($content -replace "\r\n", "`n"))
                    }
                    if ($embedRecords.Count -gt 0) {
                        $null = $md.AppendLine("")
                        $null = $md.AppendLine("### Embeds")
                        foreach ($er in $embedRecords) {
                            $titleLine = if ($er.title) { "**$($er.title)**" } else { "(embed)" }
                            if ($er.url) {
                                $titleLine += " ($($er.url))"
                            }
                            $null = $md.AppendLine("- $titleLine")
                            if ($er.description) {
                                $null = $md.AppendLine("  $($er.description -replace '\r?\n', ' ')")
                            }
                        }
                    }
                    if ($savedAttachments.Count -gt 0) {
                        $null = $md.AppendLine("")
                        $null = $md.AppendLine("### Attachments")
                        foreach ($sa in $savedAttachments) {
                            if ($sa.saved_path) {
                                $null = $md.AppendLine("- [$($sa.filename)](./$($sa.saved_path))")
                            } else {
                                $null = $md.AppendLine("- $($sa.filename) ($($sa.url))")
                            }
                        }
                    }
                    $null = $md.AppendLine("")
                    $null = $md.AppendLine("---")
                    $null = $md.AppendLine("")
                }
            } finally {
                $dlClient.Dispose()
            }

            $jsonPath = Join-Path $channelDir "messages.json"
            $mdPath = Join-Path $channelDir "messages.md"
            $jsonOutput = ConvertTo-Json -InputObject @($records.ToArray()) -Depth 8
            Write-Utf8LfFile -Path $jsonPath -Content $jsonOutput
            Write-Utf8LfFile -Path $mdPath -Content $md.ToString()

            Write-Host "SYNC COMPLETE"
            Write-Host "  channel: #$cname ($cid)"
            Write-Host "  message_count: $($messages.Count)"
            Write-Host "  downloaded_attachments: $downloadedCount"
            Write-Host "  transcript_path: $mdPath"
            Write-Host "  json_path: $jsonPath"
            if (-not $NoAttachments) {
                Write-Host "  attachments_dir: $attachDir"
            }

            if ($nonBotCount -gt 0 -and $emptyNonBotCount -eq $nonBotCount) {
                Write-Host "WARNING: Message contents came back empty. Enable 'Message Content Intent' in Discord Developer Portal -> Bot -> Privileged Gateway Intents."
            }
        }

        "archive" {
            if ([string]::IsNullOrWhiteSpace($Since)) {
                throw "archive action requires -Since in YYYY-MM-DD format (e.g. -Since '2026-12-24')."
            }
            $sinceStr = $Since.Trim()
            $untilStr = if ([string]::IsNullOrWhiteSpace($Until)) { $sinceStr } else { $Until.Trim() }
            $sinceDto = [DateTimeOffset]::Parse("${sinceStr}T00:00:00+09:00", [System.Globalization.CultureInfo]::InvariantCulture)
            $untilExclusiveDto = ([DateTimeOffset]::Parse("${untilStr}T00:00:00+09:00", [System.Globalization.CultureInfo]::InvariantCulture)).AddDays(1)
            if ($untilExclusiveDto -le $sinceDto) {
                throw "Invalid date range: -Until ($untilStr) must be on or after -Since ($sinceStr)."
            }

            $gid = Resolve-GuildId -Client $client -ExplicitGuildId $GuildId -ConfigGuildId $config.GuildId
            $listing = Get-GuildChannelsAndThreads -Client $client -ResolvedGuildId $gid
            $baseChannels = @($listing.Channels | Where-Object { $_.type -in 0, 5, 15 } | Sort-Object position, name)

            $targetMap = @{}
            $targets = New-Object System.Collections.Generic.List[object]
            foreach ($ch in $baseChannels) {
                $cid = [string]$ch.id
                if ($ch.type -in 0, 5 -and -not $targetMap.ContainsKey($cid)) {
                    $targetMap[$cid] = $true
                    $targets.Add($ch)
                }
            }
            foreach ($th in $listing.Threads) {
                $tid = [string]$th.id
                if ($th.type -in 10, 11, 12 -and -not $targetMap.ContainsKey($tid)) {
                    $targetMap[$tid] = $true
                    $targets.Add($th)
                }
            }
            foreach ($ch in $baseChannels) {
                try {
                    $archResp = Invoke-DiscordApi -Client $client -Method "GET" -Path "/channels/$($ch.id)/threads/archived/public"
                    if ($archResp -and $archResp.threads) {
                        foreach ($th in $archResp.threads) {
                            $tid = [string]$th.id
                            if ($th.type -in 10, 11, 12 -and -not $targetMap.ContainsKey($tid)) {
                                $targetMap[$tid] = $true
                                $targets.Add($th)
                            }
                        }
                    }
                } catch {
                    # Ignore if bot lacks permission or channel has no public archived threads
                }
            }

            $outRoot = Resolve-FullPath -Path $OutputDir
            Ensure-GdIgnore -DirPath (Resolve-FullPath -Path "docs/discord")
            Ensure-GdIgnore -DirPath $outRoot

            $dlClient = New-Object System.Net.Http.HttpClient
            $dlClient.Timeout = [TimeSpan]::FromSeconds(60)
            $dlClient.DefaultRequestHeaders.Add("User-Agent", $Script:UserAgent)

            $totalMessages = 0
            $totalAttachments = 0
            $channelSummaries = New-Object System.Collections.Generic.List[object]
            $archiveRecords = New-Object System.Collections.Generic.List[object]
            $usedMdNames = @{}

            try {
                foreach ($ch in $targets) {
                    $cid = [string]$ch.id
                    $cname = if ($ch.name) { [string]$ch.name } else { $cid }
                    $typeName = Get-ChannelTypeName -Type ([int]$ch.type)
                    $safeName = Sanitize-FileName -Name $cname
                    $safeKey = $safeName.ToLowerInvariant()
                    if ($usedMdNames.ContainsKey($safeKey)) {
                        $safeName = "${safeName}_$cid"
                    } else {
                        $usedMdNames[$safeKey] = $true
                    }

                    $collected = New-Object System.Collections.Generic.List[object]
                    $beforeId = ""
                    $pageCount = 0
                    $maxPages = 10
                    $fetchFailed = $false

                    while ($pageCount -lt $maxPages) {
                        $pageCount++
                        $query = "/channels/$cid/messages?limit=100"
                        if ($beforeId) {
                            $query += "&before=$beforeId"
                        }
                        try {
                            $page = @(Invoke-DiscordApi -Client $client -Method "GET" -Path $query)
                        } catch {
                            Write-Host "WARNING: Skipping #$cname ($cid): $($_.Exception.Message)"
                            $fetchFailed = $true
                            break
                        }
                        if ($page.Count -eq 0) {
                            break
                        }
                        $sortedPage = @($page | Sort-Object { [uint64]$_.id })
                        foreach ($m in $sortedPage) {
                            $kst = Parse-KstTimestamp -IsoTimestamp ([string]$m.timestamp)
                            if ($kst -ge $sinceDto -and $kst -lt $untilExclusiveDto) {
                                $collected.Add($m)
                            }
                        }
                        $oldestInPage = $sortedPage[0]
                        $oldestKst = Parse-KstTimestamp -IsoTimestamp ([string]$oldestInPage.timestamp)
                        if ($page.Count -lt 100 -or $oldestKst -lt $sinceDto) {
                            break
                        }
                        $beforeId = [string]$oldestInPage.id
                    }

                    if ($fetchFailed) {
                        $channelSummaries.Add([PSCustomObject]@{
                            id          = $cid
                            name        = $cname
                            type        = $typeName
                            messages    = 0
                            attachments = 0
                            md_file     = ""
                            status      = "error"
                        })
                        continue
                    }

                    $filtered = @($collected.ToArray() | Sort-Object { [uint64]$_.id })
                    if ($filtered.Count -eq 0) {
                        $channelSummaries.Add([PSCustomObject]@{
                            id          = $cid
                            name        = $cname
                            type        = $typeName
                            messages    = 0
                            attachments = 0
                            md_file     = ""
                            status      = "empty"
                        })
                        continue
                    }

                    $chAttachCount = 0
                    $chAttachDir = Join-Path (Join-Path $outRoot "attachments") $safeName
                    $md = New-Object System.Text.StringBuilder
                    $null = $md.AppendLine("# #$cname")
                    $null = $md.AppendLine("")
                    $null = $md.AppendLine("- Channel ID: ``$cid``")
                    $null = $md.AppendLine("- Type: ``$typeName``")
                    $null = $md.AppendLine("- Period (KST): ``$sinceStr ~ $untilStr``")
                    $null = $md.AppendLine("- Messages: $($filtered.Count)")
                    $null = $md.AppendLine("")

                    $currentDate = ""
                    $chRecords = New-Object System.Collections.Generic.List[object]
                    $nonBotCount = 0
                    $emptyNonBotCount = 0

                    foreach ($m in $filtered) {
                        $mid = [string]$m.id
                        $kst = Parse-KstTimestamp -IsoTimestamp ([string]$m.timestamp)
                        $dateKey = $kst.ToString("yyyy-MM-dd")
                        $timeStr = $kst.ToString("HH:mm:ss")
                        if ($dateKey -ne $currentDate) {
                            $currentDate = $dateKey
                            $null = $md.AppendLine("## $dateKey")
                            $null = $md.AppendLine("")
                        }

                        $authorName = if ($m.author -and $m.author.global_name) {
                            [string]$m.author.global_name
                        } elseif ($m.author -and $m.author.username) {
                            [string]$m.author.username
                        } else {
                            "unknown"
                        }
                        $isBot = [bool]($m.author -and $m.author.bot)
                        $content = if ($null -ne $m.content) { [string]$m.content } else { "" }
                        $attList = if ($m.attachments) { @($m.attachments) } else { @() }
                        $embedList = if ($m.embeds) { @($m.embeds) } else { @() }

                        if (-not $isBot) {
                            $nonBotCount++
                            if ([string]::IsNullOrWhiteSpace($content) -and $attList.Count -eq 0 -and $embedList.Count -eq 0) {
                                $emptyNonBotCount++
                            }
                        }

                        $savedAttachments = New-Object System.Collections.Generic.List[object]
                        $seenNames = @{}
                        foreach ($att in $attList) {
                            $origName = if ($att.filename) { [string]$att.filename } else { "file" }
                            $safeFile = Get-UniqueAttachmentFileName -MessageId $mid -OriginalName $origName -SeenNames $seenNames
                            $relPath = "attachments/$safeName/$safeFile"
                            $savedFlag = $false

                            if (-not $NoAttachments -and $att.url) {
                                if (-not (Test-Path -LiteralPath $chAttachDir)) {
                                    New-Item -ItemType Directory -Path $chAttachDir -Force | Out-Null
                                }
                                $localPath = Join-Path $chAttachDir $safeFile
                                if ($Force -or -not (Test-Path -LiteralPath $localPath)) {
                                    try {
                                        $bytes = $dlClient.GetByteArrayAsync([string]$att.url).GetAwaiter().GetResult()
                                        [System.IO.File]::WriteAllBytes($localPath, $bytes)
                                        $chAttachCount++
                                        $totalAttachments++
                                        $savedFlag = $true
                                    } catch {
                                        Write-Host "WARNING: Failed to download '$origName' ($mid): $($_.Exception.Message)"
                                    }
                                } else {
                                    $chAttachCount++
                                    $totalAttachments++
                                    $savedFlag = $true
                                }
                            }

                            $savedAttachments.Add([PSCustomObject]@{
                                id           = [string]$att.id
                                filename     = $origName
                                content_type = [string]$att.content_type
                                size         = $att.size
                                url          = [string]$att.url
                                saved_path   = if ($savedFlag) { $relPath } else { "" }
                            })
                        }

                        $embedRecords = New-Object System.Collections.Generic.List[object]
                        foreach ($em in $embedList) {
                            $embedRecords.Add([PSCustomObject]@{
                                title       = if ($em.title) { [string]$em.title } else { "" }
                                description = if ($em.description) { [string]$em.description } else { "" }
                                url         = if ($em.url) { [string]$em.url } else { "" }
                            })
                        }

                        $botTag = if ($isBot) { " [BOT]" } else { "" }
                        $null = $md.AppendLine("### $timeStr - $authorName$botTag")
                        $null = $md.AppendLine("- Message ID: ``$mid``")
                        if (-not [string]::IsNullOrWhiteSpace($content)) {
                            $null = $md.AppendLine("")
                            $null = $md.AppendLine(($content -replace "\r\n", "`n"))
                        }
                        if ($embedRecords.Count -gt 0) {
                            $null = $md.AppendLine("")
                            $null = $md.AppendLine("**Embeds**")
                            foreach ($er in $embedRecords) {
                                $titleLine = if ($er.title) { "**$($er.title)**" } else { "(embed)" }
                                if ($er.url) { $titleLine += " ($($er.url))" }
                                $null = $md.AppendLine("- $titleLine")
                                if ($er.description) {
                                    $null = $md.AppendLine("  $($er.description -replace '\r?\n', ' ')")
                                }
                            }
                        }
                        if ($savedAttachments.Count -gt 0) {
                            $null = $md.AppendLine("")
                            $null = $md.AppendLine("**Attachments**")
                            foreach ($sa in $savedAttachments) {
                                if ($sa.saved_path) {
                                    if (Test-IsImageFileName -Name $sa.filename) {
                                        $null = $md.AppendLine("- [$($sa.filename)](./$($sa.saved_path))")
                                        $null = $md.AppendLine("  ![$($sa.filename)](./$($sa.saved_path))")
                                    } else {
                                        $null = $md.AppendLine("- [$($sa.filename)](./$($sa.saved_path))")
                                    }
                                } else {
                                    $null = $md.AppendLine("- $($sa.filename) ($($sa.url))")
                                }
                            }
                        }
                        $null = $md.AppendLine("")
                        $null = $md.AppendLine("---")
                        $null = $md.AppendLine("")

                        $chRecords.Add([PSCustomObject]@{
                            id            = $mid
                            timestamp_kst = $kst.ToString("yyyy-MM-ddTHH:mm:ss+09:00")
                            author        = $authorName
                            is_bot        = $isBot
                            content       = $content
                            attachments   = $savedAttachments.ToArray()
                            embeds        = $embedRecords.ToArray()
                        })
                    }

                    $mdFileName = "$safeName.md"
                    $mdFilePath = Join-Path $outRoot $mdFileName
                    Write-Utf8LfFile -Path $mdFilePath -Content $md.ToString()

                    $totalMessages += $filtered.Count
                    $channelSummaries.Add([PSCustomObject]@{
                        id          = $cid
                        name        = $cname
                        type        = $typeName
                        messages    = $filtered.Count
                        attachments = $chAttachCount
                        md_file     = $mdFileName
                        status      = "ok"
                    })
                    $archiveRecords.Add([PSCustomObject]@{
                        channel_id   = $cid
                        channel_name = $cname
                        type         = $typeName
                        messages     = $chRecords.ToArray()
                    })

                    if ($nonBotCount -gt 0 -and $emptyNonBotCount -eq $nonBotCount) {
                        Write-Host "WARNING: #$cname message contents came back empty. Enable 'Message Content Intent' in Discord Developer Portal -> Bot."
                    }
                }
            } finally {
                $dlClient.Dispose()
            }

            $readme = New-Object System.Text.StringBuilder
            $null = $readme.AppendLine("# Discord Archive ($sinceStr ~ $untilStr KST)")
            $null = $readme.AppendLine("")
            $null = $readme.AppendLine("- Guild ID: ``$gid``")
            $null = $readme.AppendLine("- Archived At (KST): ``$([DateTimeOffset]::UtcNow.ToOffset([TimeSpan]::FromHours(9)).ToString('yyyy-MM-ddTHH:mm:ss+09:00'))``")
            $null = $readme.AppendLine("- Total Channels/Threads Checked: $($channelSummaries.Count)")
            $null = $readme.AppendLine("- Total Messages: $totalMessages")
            $null = $readme.AppendLine("- Total Attachments Saved: $totalAttachments")
            $null = $readme.AppendLine("")
            $null = $readme.AppendLine("| Channel | Type | Messages | Attachments | File |")
            $null = $readme.AppendLine("| --- | --- | ---: | ---: | --- |")
            foreach ($cs in $channelSummaries) {
                $fileCol = if ($cs.md_file) { "[$($cs.md_file)](./$($cs.md_file))" } elseif ($cs.status -eq "error") { "(access error)" } else { "(0 messages)" }
                $null = $readme.AppendLine("| #$($cs.name) | $($cs.type) | $($cs.messages) | $($cs.attachments) | $fileCol |")
            }

            $readmePath = Join-Path $outRoot "README.md"
            $archiveJsonPath = Join-Path $outRoot "archive.json"
            Write-Utf8LfFile -Path $readmePath -Content $readme.ToString()
            Write-Utf8LfFile -Path $archiveJsonPath -Content (ConvertTo-Json -InputObject @($archiveRecords.ToArray()) -Depth 9)

            Write-Host "ARCHIVE COMPLETE"
            Write-Host "  period_kst: $sinceStr ~ $untilStr"
            Write-Host "  channels_checked: $($channelSummaries.Count)"
            Write-Host "  total_messages: $totalMessages"
            Write-Host "  total_attachments: $totalAttachments"
            Write-Host "  readme_path: $readmePath"
            Write-Host "  json_path: $archiveJsonPath"
        }

        "send" {
            $channel = Resolve-Channel -Client $client `
                -ExplicitChannelId $ChannelId `
                -ExplicitChannelName $ChannelName `
                -ConfigDefaultChannel $config.DefaultChannel `
                -ExplicitGuildId $GuildId `
                -ConfigGuildId $config.GuildId

            $cid = [string]$channel.id
            $cname = if ($channel.name) { [string]$channel.name } else { $cid }

            $textToSend = $Message
            if (-not [string]::IsNullOrWhiteSpace($MessageFile)) {
                $msgFilePath = Resolve-FullPath -Path $MessageFile
                if (-not (Test-Path -LiteralPath $msgFilePath)) {
                    throw "MessageFile not found: $msgFilePath"
                }
                $textToSend = [System.IO.File]::ReadAllText($msgFilePath, [System.Text.Encoding]::UTF8)
            }

            $hasAttach = -not [string]::IsNullOrWhiteSpace($AttachFile)
            $attachFullPath = ""
            if ($hasAttach) {
                $attachFullPath = Resolve-FullPath -Path $AttachFile
                if (-not (Test-Path -LiteralPath $attachFullPath)) {
                    throw "AttachFile not found: $attachFullPath"
                }
            }

            $chunks = @(Split-DiscordMessage -Text $textToSend -MaxLength $Script:MaxChunkLength)
            if ($chunks.Count -eq 0 -and -not $hasAttach) {
                throw "Nothing to send. Provide -Message, -MessageFile, or -AttachFile."
            }

            $sentIds = New-Object System.Collections.Generic.List[string]
            if ($chunks.Count -eq 0 -and $hasAttach) {
                $fileName = [System.IO.Path]::GetFileName($attachFullPath)
                $fileBytes = [System.IO.File]::ReadAllBytes($attachFullPath)
                $multipart = New-Object System.Net.Http.MultipartFormDataContent
                $payloadJson = '{"content":""}'
                $payloadContent = New-Object System.Net.Http.StringContent($payloadJson, [System.Text.Encoding]::UTF8, "application/json")
                $multipart.Add($payloadContent, "payload_json")
                $fileContent = New-Object System.Net.Http.ByteArrayContent -ArgumentList (, $fileBytes)
                $multipart.Add($fileContent, "files[0]", $fileName)
                $resp = Invoke-DiscordApi -Client $client -Method "POST" -Path "/channels/$cid/messages" -Content $multipart
                if ($resp -and $resp.id) { $sentIds.Add([string]$resp.id) }
            } else {
                for ($i = 0; $i -lt $chunks.Count; $i++) {
                    $isLast = ($i -eq ($chunks.Count - 1))
                    $payloadJson = ConvertTo-Json -InputObject @{ content = $chunks[$i] } -Compress
                    if ($hasAttach -and $isLast) {
                        $fileName = [System.IO.Path]::GetFileName($attachFullPath)
                        $fileBytes = [System.IO.File]::ReadAllBytes($attachFullPath)
                        $multipart = New-Object System.Net.Http.MultipartFormDataContent
                        $payloadContent = New-Object System.Net.Http.StringContent($payloadJson, [System.Text.Encoding]::UTF8, "application/json")
                        $multipart.Add($payloadContent, "payload_json")
                        $fileContent = New-Object System.Net.Http.ByteArrayContent -ArgumentList (, $fileBytes)
                        $multipart.Add($fileContent, "files[0]", $fileName)
                        $resp = Invoke-DiscordApi -Client $client -Method "POST" -Path "/channels/$cid/messages" -Content $multipart
                    } else {
                        $body = New-Object System.Net.Http.StringContent($payloadJson, [System.Text.Encoding]::UTF8, "application/json")
                        $resp = Invoke-DiscordApi -Client $client -Method "POST" -Path "/channels/$cid/messages" -Content $body
                    }
                    if ($resp -and $resp.id) { $sentIds.Add([string]$resp.id) }
                }
            }

            Write-Host "SEND COMPLETE"
            Write-Host "  channel: #$cname ($cid)"
            Write-Host "  chunks: $(if ($chunks.Count -eq 0) { 1 } else { $chunks.Count })"
            Write-Host "  message_ids: $($sentIds -join ', ')"
        }
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)"
    exit 1
} finally {
    $client.Dispose()
}
