param(
    [switch] $Once,
    [switch] $Write,
    [int] $ParentPid = 0,
    [int] $IntervalMs = 1000
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$archiveCopyFormat = 'ClipboardVault.Copy'
# 发现序列号变化后先等一等：截图工具此时可能还在写剪贴板/落盘，延迟渲染的数据最脆弱。
$settleMs = 400
# 同一序列号内的重试间隔（毫秒）。用完就放弃这一份，绝不反复重读同一个序列号。
$readRetryDelays = @(0, 80, 200)

function Send-Message([object] $Value) {
    [Console]::Out.WriteLine(($Value | ConvertTo-Json -Compress -Depth 4))
    [Console]::Out.Flush()
}

function Write-ArchiveCopy([object] $Payload) {
    $data = New-Object System.Windows.Forms.DataObject
    $data.SetData($archiveCopyFormat, $false, '1')
    if ($Payload.text -is [string]) {
        $data.SetText($Payload.text, [System.Windows.Forms.TextDataFormat]::UnicodeText)
        [System.Windows.Forms.Clipboard]::SetDataObject($data, $true, 5, 100)
        return
    }
    if ($Payload.png -isnot [string]) { throw 'Invalid clipboard payload' }
    $bytes = [Convert]::FromBase64String($Payload.png)
    $stream = [System.IO.MemoryStream]::new($bytes)
    try {
        $picture = [System.Drawing.Image]::FromStream($stream)
        try {
            $bitmap = [System.Drawing.Bitmap]::new($picture)
            try {
                $data.SetImage($bitmap)
                [System.Windows.Forms.Clipboard]::SetDataObject($data, $true, 5, 100)
            } finally { $bitmap.Dispose() }
        } finally { $picture.Dispose() }
    } finally { $stream.Dispose() }
}

function Read-ClipboardSnapshot {
    param([switch] $IgnoreArchiveCopy, [int] $Seq = -1)
    # 只取一次 IDataObject：每多查一个格式，延迟渲染的宿主进程就要多渲染一次。
    $data = [System.Windows.Forms.Clipboard]::GetDataObject()
    if ($null -eq $data) { return @{ kind = 'empty' } }
    if ($IgnoreArchiveCopy -and $data.GetDataPresent($archiveCopyFormat)) { return @{ kind = 'empty' } }
    if ($data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
        $paths = @()
        foreach ($item in $data.GetData([System.Windows.Forms.DataFormats]::FileDrop)) { $paths += [string] $item }
        if ($paths.Count -gt 0) { return @{ kind = 'files'; paths = $paths; seq = $Seq } }
    }
    if ($data.GetDataPresent([System.Windows.Forms.DataFormats]::Bitmap)) {
        $picture = $data.GetData([System.Windows.Forms.DataFormats]::Bitmap)
        if ($null -ne $picture) {
            try {
                $stream = New-Object System.IO.MemoryStream
                try {
                    $picture.Save($stream, [System.Drawing.Imaging.ImageFormat]::Png)
                    if ($stream.Length -le 20971520) {
                        return @{ kind = 'image'; png = [Convert]::ToBase64String($stream.ToArray()); seq = $Seq }
                    }
                    return @{ kind = 'oversize-image' }
                } finally { $stream.Dispose() }
            } finally { if ($picture -is [System.IDisposable]) { $picture.Dispose() } }
        }
    }
    if ($data.GetDataPresent([System.Windows.Forms.DataFormats]::UnicodeText)) {
        $value = [string] $data.GetData([System.Windows.Forms.DataFormats]::UnicodeText)
        if (-not [string]::IsNullOrWhiteSpace($value)) { return @{ kind = 'text'; text = $value; seq = $Seq } }
    }
    return @{ kind = 'empty' }
}

function Read-WithRetry([int] $Seq) {
    $lastError = $null
    foreach ($delay in $readRetryDelays) {
        if ($delay -gt 0) { Start-Sleep -Milliseconds $delay }
        try { return Read-ClipboardSnapshot -IgnoreArchiveCopy -Seq $Seq }
        catch { $lastError = $_ }
    }
    # 别的程序短暂占用剪贴板是常态：跳过这一份即可，不要退出（退出会让上层长期降级）。
    [Console]::Error.WriteLine('clipboard read skipped: ' + $lastError)
    return $null
}

if ($Write) {
    [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
    Write-ArchiveCopy ([Console]::In.ReadLine() | ConvertFrom-Json)
    exit 0
}

if ($Once) {
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try { Send-Message (Read-ClipboardSnapshot -Seq (-1)); exit 0 }
        catch { Start-Sleep -Milliseconds 200 }
    }
    [Console]::Error.WriteLine('Clipboard API unavailable'); exit 1
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ClipboardSequence {
    [DllImport("user32.dll")]
    public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")]
    public static extern IntPtr GetClipboardOwner();
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
}
'@

# 剪贴板所有者是否还活着。宿主崩溃后会留下"延迟渲染"数据，去读它会把剪贴板拖住很久。
function Test-ClipboardOwnerAlive {
    try {
        $handle = [ClipboardSequence]::GetClipboardOwner()
        if ($handle -eq [IntPtr]::Zero) { return $true }   # 所有权已由 OLE 托管，正常
        $ownerPid = [uint32] 0
        [void] [ClipboardSequence]::GetWindowThreadProcessId($handle, [ref] $ownerPid)
        if ($ownerPid -eq 0) { return $true }
        try { [void] [System.Diagnostics.Process]::GetProcessById([int] $ownerPid); return $true }
        catch { return $false }
    } catch { return $true }
}

# 启动时只记录序列号，等下一次复制后再读取内容。
$previous = [ClipboardSequence]::GetClipboardSequenceNumber()
Send-Message @{ kind = 'ready' }
while ($true) {
    if ($ParentPid -gt 0) {
        try { [void] [System.Diagnostics.Process]::GetProcessById($ParentPid) }
        catch { break }
    }
    Start-Sleep -Milliseconds $IntervalMs
    $current = [ClipboardSequence]::GetClipboardSequenceNumber()
    if ($current -eq $previous) { continue }
    # 先把这个序列号消费掉：即便读取失败也不会回头重读同一份。
    $previous = $current
    Start-Sleep -Milliseconds $settleMs
    if (-not (Test-ClipboardOwnerAlive)) { continue }
    $snapshot = Read-WithRetry $current
    if ($null -eq $snapshot) { continue }
    try { Send-Message $snapshot } catch { break }
}
