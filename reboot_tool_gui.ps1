#Requires -Version 5.1
#Requires -RunAsAdministrator

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# =================================================================================
# SCRIPT-WIDE VARIABLES & STATE MANAGEMENT
# =================================================================================
$script:logFilePath = ""
$script:mainForm = $null
$script:logBox = $null
$script:jobTimer = $null
$script:progressBar = $null
$script:deviceGrid = $null
$script:fastbootTimer = $null
$script:fastbootRunning = $false
$script:adbLogBox = $null
$script:fastbootLogBox = $null
$script:fastbootCycle = 0
$script:deviceContexts = @()
$script:anyWifiSelected = $false
$script:stopReason = ""

# --- State Machine Variables ---
$script:testState = "IDLE" # IDLE, RUNNING, STOPPING
$script:testParams = @{}
$script:wasWifiAutoConnect = $false

# OPT_20250204 - Configuration Constants (Magic Numbers extracted)
$script:CONFIG = @{
    JobTimerIntervalMs = 5000        # Timer tick interval in milliseconds
    WifiReconnectTimeoutSec = 90     # WiFi reconnect timeout
    UsbReconnectTimeoutSec = 120     # USB reconnect timeout  
    AdbConnectTimeoutSec = 60        # ADB WiFi connect timeout
    PostWifiDelaySec = 60            # Delay after non-NW_ WiFi connect
    MaxPingAttempts = 10             # Maximum ping retry attempts
    LogcatMaxLines = 2000            # Maximum logcat lines to retrieve
    MinScreenshotBytes = 1024        # Minimum valid screenshot size
}
$script:logsDir = Join-Path -Path $PSScriptRoot -ChildPath "logs"  # OPT_20250204 - Unified logs path


# =================================================================================
# HELPER FUNCTIONS
# =================================================================================

# Centralized logging for both file and UI
function Write-Log {
    param(
        [string]$Message,
        [System.Drawing.Color]$Color = [System.Drawing.Color]::Black,
        [System.Windows.Forms.RichTextBox]$TargetLogBox = $null
    )
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logEntry = "[${timestamp}] $Message"
    if (-not [string]::IsNullOrWhiteSpace($script:logFilePath)) { Add-Content -Path $script:logFilePath -Value $logEntry }
    $target = if ($TargetLogBox) { $TargetLogBox } else { $script:logBox }
    if ($target) {
        $target.SelectionColor = $Color
        $target.AppendText($logEntry + "`r`n")
        $target.ScrollToCaret()
    }
}

function Write-DeviceLog {
    param(
        [string]$Device,
        [string]$Message,
        [System.Drawing.Color]$Color = [System.Drawing.Color]::Black
    )
    Write-Log -Message "[$Device] $Message" -Color $Color
}

# --- NATIVE WLAN API for getting SSID (Most Robust Method) ---
# OPT_20250204 - Check if type already exists to avoid recompilation
if (-not ([System.Management.Automation.PSTypeName]'WlanApi.Wlan').Type) {
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
namespace WlanApi
{
    public enum WLAN_INTERFACE_STATE
    {
        wlan_interface_state_not_ready = 0, wlan_interface_state_connected = 1, wlan_interface_state_ad_hoc_network_formed = 2,
        wlan_interface_state_disconnecting = 3, wlan_interface_state_disconnected = 4, wlan_interface_state_associating = 5,
        wlan_interface_state_discovering = 6, wlan_interface_state_authenticating = 7
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct WLAN_INTERFACE_INFO { 
        public Guid InterfaceGuid;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string strInterfaceDescription;
        public WLAN_INTERFACE_STATE isState;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct WLAN_INTERFACE_INFO_LIST {
        public int dwNumberOfItems;
        public int dwIndex;
        public WLAN_INTERFACE_INFO[] InterfaceInfo;
        public WLAN_INTERFACE_INFO_LIST(IntPtr pList) {
            dwNumberOfItems = Marshal.ReadInt32(pList, 0);
            dwIndex = Marshal.ReadInt32(pList, 4);
            InterfaceInfo = new WLAN_INTERFACE_INFO[dwNumberOfItems];
            IntPtr pWlanInterfaceInfo = new IntPtr(pList.ToInt64() + 8);
            for (int i = 0; i < dwNumberOfItems; i++) {
                InterfaceInfo[i] = (WLAN_INTERFACE_INFO)Marshal.PtrToStructure(pWlanInterfaceInfo, typeof(WLAN_INTERFACE_INFO));
                pWlanInterfaceInfo = new IntPtr(pWlanInterfaceInfo.ToInt64() + Marshal.SizeOf(typeof(WLAN_INTERFACE_INFO)));
            }
        }
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct DOT11_SSID {
        public uint uSSIDLength;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string ucSSID;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct WLAN_CONNECTION_ATTRIBUTES {
        public WLAN_INTERFACE_STATE isState;
        public int wlanConnectionMode;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string strProfileName;
        public WLAN_ASSOCIATION_ATTRIBUTES wlanAssociationAttributes;
        public int wlanSecurityAttributes;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct WLAN_ASSOCIATION_ATTRIBUTES {
        public DOT11_SSID dot11Ssid;
        public int dot11BssType;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 6)]
        public byte[] dot11Bssid;
        public int phyType;
        public uint dot11PhyIndex;
        public uint wlanSignalQuality;
        public uint ulRxRate;
        public uint ulTxRate;
    }
    public class Wlan {
        [DllImport("wlanapi.dll")] public static extern int WlanOpenHandle(int dwClientVersion, IntPtr pReserved, out int pdwNegotiatedVersion, out IntPtr phClientHandle);
        [DllImport("wlanapi.dll")] public static extern int WlanCloseHandle(IntPtr hClientHandle, IntPtr pReserved);
        [DllImport("wlanapi.dll")] public static extern int WlanEnumInterfaces(IntPtr hClientHandle, IntPtr pReserved, out IntPtr ppInterfaceList);
        [DllImport("wlanapi.dll")] public static extern int WlanQueryInterface(IntPtr hClientHandle, ref Guid pInterfaceGuid, int opCode, IntPtr pReserved, out int pdwDataSize, out IntPtr ppData, out int wlanOpcodeValueType);
        [DllImport("wlanapi.dll")] public static extern void WlanFreeMemory(IntPtr pMemory);
    }
}
'@ -ReferencedAssemblies System.dll, System.Core.dll
} # OPT_20250204 - End of type existence check

function Get-CurrentSsid-Native {
    $clientHandle = [IntPtr]::Zero
    $interfaceList = [IntPtr]::Zero
    try {
        $negotiatedVersion = 0
        if ([WlanApi.Wlan]::WlanOpenHandle(2, [IntPtr]::Zero, [ref]$negotiatedVersion, [ref]$clientHandle) -ne 0) { return "" }
        if ([WlanApi.Wlan]::WlanEnumInterfaces($clientHandle, [IntPtr]::Zero, [ref]$interfaceList) -ne 0) { return "" }
        $wlanList = New-Object WlanApi.WLAN_INTERFACE_INFO_LIST($interfaceList)
        foreach ($info in $wlanList.InterfaceInfo) {
            if ($info.isState -eq [WlanApi.WLAN_INTERFACE_STATE]::wlan_interface_state_connected) {
                $pData = [IntPtr]::Zero; $dataSize = 0; $opCode = 0; $guid = $info.InterfaceGuid
                if ([WlanApi.Wlan]::WlanQueryInterface($clientHandle, [ref]$guid, 7, [IntPtr]::Zero, [ref]$dataSize, [ref]$pData, [ref]$opCode) -eq 0) {
                    $attributes = [System.Runtime.InteropServices.Marshal]::PtrToStructure($pData, [WlanApi.WLAN_CONNECTION_ATTRIBUTES])
                    [WlanApi.Wlan]::WlanFreeMemory($pData)
                    $ssid = $attributes.wlanAssociationAttributes.dot11Ssid
                    if ($ssid.uSSIDLength -gt 0) { return $ssid.ucSSID.Substring(0, [System.Convert]::ToInt32($ssid.uSSIDLength)) }
                }
            }
        }
    } finally {
        if ($interfaceList -ne [IntPtr]::Zero) { [void][WlanApi.Wlan]::WlanFreeMemory($interfaceList) }
        if ($clientHandle -ne [IntPtr]::Zero) { [void][WlanApi.Wlan]::WlanCloseHandle($clientHandle, [IntPtr]::Zero) }
    }
    return ""
}

function Get-CurrentSsid-Netsh {
    try {
        $output = netsh wlan show interfaces
        foreach($line in $output) {
            if ($line -match '^\s*SSID\s*:\s*(.+)$' -and $line -notmatch "BSSID") {
                 return $Matches[1].Trim()
            }
        }
    } catch {
        Write-Log "Error checking Wi-Fi status with netsh: $_" -Color Red
    }
    return ""
}

function Get-AdbDevices {
    $devices = @()
    try {
        $adbOutput = adb devices 2>&1
        $lines = if ($adbOutput -is [string]) { $adbOutput -split "`r?`n" } else { $adbOutput }
        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            if ($line -match "^\s*List of devices attached") { continue }
            if ($line -match "^(?<id>\S+)\s+device\s*$") {
                $devices += $Matches["id"].Trim()
            }
        }
    } catch {}
    return $devices
}

function Get-AvailableSsids {
    param([bool]$ShowAll = $false)
    $ssidList = New-Object System.Collections.Generic.List[string]
    try {
        $scan = netsh wlan show networks
        foreach ($line in $scan) {
            if ($line -match "^\s*SSID *\d+ *:\s*(.+)$") {
                $ssid = $Matches[1].Trim()
                if (-not [string]::IsNullOrEmpty($ssid)) {
                    if ($ShowAll) {
                        if (-not $ssidList.Contains($ssid)) { $ssidList.Add($ssid) }
                    } elseif ($ssid -match "^NW_") {
                        if (-not $ssidList.Contains($ssid)) { $ssidList.Add($ssid) }
                    }
                }
            }
        }
    } catch {
        Write-Log "Error scanning for Wi-Fi networks: $_" -Color Red
    }
    return $ssidList
}

function Initialize-DeviceGridColumns {
    if (-not $deviceGrid) { return }
    if ($deviceGrid.Columns.Count -gt 0) { return }

    try {
        $deviceGrid.AutoGenerateColumns = $false
        $deviceGrid.Columns.Clear()

        $useColumn = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
        $useColumn.Name = "Use"
        $useColumn.HeaderText = "Use"
        $useColumn.Width = 40

        $deviceColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $deviceColumn.Name = "Device"
    $deviceColumn.HeaderText = "ADB Device"
        $deviceColumn.ReadOnly = $true
        $deviceColumn.AutoSizeMode = "Fill"

        $rebootColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $rebootColumn.Name = "RebootTimes"
    $rebootColumn.HeaderText = "Per-Device"
    $rebootColumn.ToolTipText = "Overrides default reboot times for this device."
    $rebootColumn.Width = 90

        [void]$deviceGrid.Columns.Add($useColumn)
        [void]$deviceGrid.Columns.Add($deviceColumn)
        [void]$deviceGrid.Columns.Add($rebootColumn)
    } catch {
        Write-Log "Failed to rebuild device grid columns: $_" -Color Red
    }
}

function Register-DeviceGridEvents {
    if (-not $deviceGrid) { return }

    $deviceGrid.Add_CurrentCellDirtyStateChanged({
        param($evtSender, $e)
        if ($evtSender.IsCurrentCellDirty) {
            $evtSender.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit)
        }
    })
    $deviceGrid.Add_CellValueChanged({
        param($evtSender, $e)
        if ($e.ColumnIndex -ge 0 -and $evtSender.Columns[$e.ColumnIndex].Name -eq "Use") { Update-WifiVisibility }
    })
    $deviceGrid.Add_DataError({
        param($evtSender, $e)
        $e.ThrowException = $false
    })
}

function Reset-DeviceGrid {
    if ($script:deviceGrid) {
        $deviceGroup.Controls.Remove($script:deviceGrid)
        $script:deviceGrid.Dispose()
        $script:deviceGrid = $null
    }

    $script:deviceGrid = New-Object System.Windows.Forms.DataGridView
    $script:deviceGrid.Location = New-Object System.Drawing.Point(15, 15)
    $script:deviceGrid.Size = New-Object System.Drawing.Size(520, 60)
    $script:deviceGrid.AllowUserToAddRows = $false
    $script:deviceGrid.AllowUserToDeleteRows = $false
    $script:deviceGrid.AllowUserToResizeRows = $false
    $script:deviceGrid.RowHeadersVisible = $false
    $script:deviceGrid.MultiSelect = $false
    $script:deviceGrid.SelectionMode = "FullRowSelect"
    $script:deviceGrid.EditMode = "EditOnEnter"
    $script:deviceGrid.AutoGenerateColumns = $false
    $script:deviceGrid.ColumnHeadersVisible = $true
    $script:deviceGrid.ColumnHeadersHeightSizeMode = "AutoSize"
    $script:deviceGrid.RowTemplate.Height = 22
    $script:deviceGrid.EnableHeadersVisualStyles = $false
    $script:deviceGrid.BackgroundColor = [System.Drawing.Color]::White
    $script:deviceGrid.GridColor = [System.Drawing.Color]::LightGray
    $script:deviceGrid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::Gainsboro
    $script:deviceGrid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::Black
    $script:deviceGrid.DefaultCellStyle.BackColor = [System.Drawing.Color]::White
    $script:deviceGrid.DefaultCellStyle.ForeColor = [System.Drawing.Color]::Black
    $script:deviceGrid.ForeColor = [System.Drawing.Color]::Black
    $deviceGroup.Controls.Add($script:deviceGrid)

    Initialize-DeviceGridColumns
    Register-DeviceGridEvents
}

# =================================================================================
# FORM CONTROLS INITIALIZATION
# =================================================================================
# Main Form
$mainForm = New-Object System.Windows.Forms.Form; $mainForm.Text = "Android Auto Reboot Tool"; $mainForm.Size = New-Object System.Drawing.Size(700, 650); $mainForm.StartPosition = "CenterScreen"; $mainForm.FormBorderStyle = "FixedSingle"; $mainForm.MaximizeBox = $false; $script:mainForm = $mainForm

# --- Tabs ---
$tabControl = New-Object System.Windows.Forms.TabControl; $tabControl.Location = New-Object System.Drawing.Point(10, 10); $tabControl.Size = New-Object System.Drawing.Size(665, 610); $mainForm.Controls.Add($tabControl)
$tabReboot = New-Object System.Windows.Forms.TabPage; $tabReboot.Text = "ADB Reboot"; [void]$tabControl.TabPages.Add($tabReboot)
$tabFastboot = New-Object System.Windows.Forms.TabPage; $tabFastboot.Text = "Fastboot Stress"; [void]$tabControl.TabPages.Add($tabFastboot)

# --- GroupBox: Device Selection ---
$deviceGroup = New-Object System.Windows.Forms.GroupBox; $deviceGroup.Text = "1. Device Selection"; $deviceGroup.Location = New-Object System.Drawing.Point(10, 10); $deviceGroup.Size = New-Object System.Drawing.Size(635, 120); $tabReboot.Controls.Add($deviceGroup)
$deviceLabel = New-Object System.Windows.Forms.Label; $deviceLabel.Text = "ADB Devices:"; $deviceLabel.Location = New-Object System.Drawing.Point(15, 20); $deviceLabel.Size = New-Object System.Drawing.Size(80, 20); $deviceLabel.Visible = $false; $deviceGroup.Controls.Add($deviceLabel)
Reset-DeviceGrid
$refreshDevicesButton = New-Object System.Windows.Forms.Button; $refreshDevicesButton.Text = "Refresh"; $refreshDevicesButton.Location = New-Object System.Drawing.Point(550, 15); $refreshDevicesButton.Size = New-Object System.Drawing.Size(80, 25); $deviceGroup.Controls.Add($refreshDevicesButton)
$wifiSsidLabel = New-Object System.Windows.Forms.Label; $wifiSsidLabel.Text = "Wi-Fi SSID:"; $wifiSsidLabel.Location = New-Object System.Drawing.Point(15, 80); $wifiSsidLabel.Size = New-Object System.Drawing.Size(80, 20); $wifiSsidLabel.Visible = $false; $deviceGroup.Controls.Add($wifiSsidLabel)
$wifiSsidComboBox = New-Object System.Windows.Forms.ComboBox; $wifiSsidComboBox.Location = New-Object System.Drawing.Point(100, 78); $wifiSsidComboBox.Size = New-Object System.Drawing.Size(250, 25); $wifiSsidComboBox.DropDownStyle = "DropDownList"; $wifiSsidComboBox.Visible = $false; $deviceGroup.Controls.Add($wifiSsidComboBox)
$refreshWifiButton = New-Object System.Windows.Forms.Button; $refreshWifiButton.Text = "Refresh"; $refreshWifiButton.Location = New-Object System.Drawing.Point(360, 77); $refreshWifiButton.Size = New-Object System.Drawing.Size(80, 25); $refreshWifiButton.Visible = $false; $deviceGroup.Controls.Add($refreshWifiButton)
$showAllSsidCheckBox = New-Object System.Windows.Forms.CheckBox; $showAllSsidCheckBox.Text = "Show All"; $showAllSsidCheckBox.Location = New-Object System.Drawing.Point(450, 80); $showAllSsidCheckBox.Size = New-Object System.Drawing.Size(80, 20); $showAllSsidCheckBox.Visible = $false; $deviceGroup.Controls.Add($showAllSsidCheckBox)
# --- GroupBox: Test Configuration ---
$configGroup = New-Object System.Windows.Forms.GroupBox; $configGroup.Text = "2. Test Configuration"; $configGroup.Location = New-Object System.Drawing.Point(10, 130); $configGroup.Size = New-Object System.Drawing.Size(635, 90); $tabReboot.Controls.Add($configGroup)
$rebootTimesLabel = New-Object System.Windows.Forms.Label; $rebootTimesLabel.Text = "Default Reboots:"; $rebootTimesLabel.Location = New-Object System.Drawing.Point(15, 28); $rebootTimesLabel.Size = New-Object System.Drawing.Size(120, 20); $configGroup.Controls.Add($rebootTimesLabel)
$rebootTimesNumeric = New-Object System.Windows.Forms.NumericUpDown; $rebootTimesNumeric.Location = New-Object System.Drawing.Point(135, 26); $rebootTimesNumeric.Size = New-Object System.Drawing.Size(70, 25); $rebootTimesNumeric.Minimum = 1; $rebootTimesNumeric.Maximum = 9999; $rebootTimesNumeric.Value = 10; $configGroup.Controls.Add($rebootTimesNumeric)
$pingEnabledCheckBox = New-Object System.Windows.Forms.CheckBox; $pingEnabledCheckBox.Text = "Enable Ping"; $pingEnabledCheckBox.Location = New-Object System.Drawing.Point(225, 28); $pingEnabledCheckBox.Size = New-Object System.Drawing.Size(95, 20); $pingEnabledCheckBox.Checked = $true; $configGroup.Controls.Add($pingEnabledCheckBox)
$pingIpLabel = New-Object System.Windows.Forms.Label; $pingIpLabel.Text = "Target IP:"; $pingIpLabel.Location = New-Object System.Drawing.Point(330, 28); $pingIpLabel.Size = New-Object System.Drawing.Size(70, 20); $configGroup.Controls.Add($pingIpLabel)
$pingIpTextBox = New-Object System.Windows.Forms.TextBox; $pingIpTextBox.Location = New-Object System.Drawing.Point(400, 26); $pingIpTextBox.Size = New-Object System.Drawing.Size(115, 25); $pingIpTextBox.Text = "192.168.42.120"; $configGroup.Controls.Add($pingIpTextBox)
$autoScreenshotCheckBox = New-Object System.Windows.Forms.CheckBox; $autoScreenshotCheckBox.Text = "Auto Shot"; $autoScreenshotCheckBox.Location = New-Object System.Drawing.Point(530, 28); $autoScreenshotCheckBox.Size = New-Object System.Drawing.Size(90, 20); $autoScreenshotCheckBox.Checked = $true; $configGroup.Controls.Add($autoScreenshotCheckBox)
$cycleDelayLabel = New-Object System.Windows.Forms.Label; $cycleDelayLabel.Text = "Monitor Delay(s):"; $cycleDelayLabel.Location = New-Object System.Drawing.Point(15, 58); $cycleDelayLabel.Size = New-Object System.Drawing.Size(110, 20); $configGroup.Controls.Add($cycleDelayLabel)
$cycleDelayNumeric = New-Object System.Windows.Forms.NumericUpDown; $cycleDelayNumeric.Location = New-Object System.Drawing.Point(135, 56); $cycleDelayNumeric.Size = New-Object System.Drawing.Size(70, 25); $cycleDelayNumeric.Minimum = 0; $cycleDelayNumeric.Maximum = 9999; $cycleDelayNumeric.Value = 40; $configGroup.Controls.Add($cycleDelayNumeric)
$logcatKeywordLabel = New-Object System.Windows.Forms.Label; $logcatKeywordLabel.Text = "Logcat:"; $logcatKeywordLabel.Location = New-Object System.Drawing.Point(225, 58); $logcatKeywordLabel.Size = New-Object System.Drawing.Size(55, 20); $configGroup.Controls.Add($logcatKeywordLabel)
$logcatKeywordTextBox = New-Object System.Windows.Forms.TextBox; $logcatKeywordTextBox.Location = New-Object System.Drawing.Point(285, 56); $logcatKeywordTextBox.Size = New-Object System.Drawing.Size(370, 25); $logcatKeywordTextBox.Anchor = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right; $configGroup.Controls.Add($logcatKeywordTextBox)

# --- Tab: Fastboot Stress ---
$fastbootGroup = New-Object System.Windows.Forms.GroupBox; $fastbootGroup.Text = "Fastboot Bootloader Stress"; $fastbootGroup.Location = New-Object System.Drawing.Point(10, 10); $fastbootGroup.Size = New-Object System.Drawing.Size(635, 90); $tabFastboot.Controls.Add($fastbootGroup)
$fastbootDelayLabel = New-Object System.Windows.Forms.Label; $fastbootDelayLabel.Text = "Fastboot Delay (s):"; $fastbootDelayLabel.Location = New-Object System.Drawing.Point(15, 28); $fastbootDelayLabel.Size = New-Object System.Drawing.Size(120, 20); $fastbootGroup.Controls.Add($fastbootDelayLabel)
$fastbootDelayBox = New-Object System.Windows.Forms.NumericUpDown; $fastbootDelayBox.Minimum = 1; $fastbootDelayBox.Maximum = 120; $fastbootDelayBox.Value = 3; $fastbootDelayBox.Location = New-Object System.Drawing.Point(140, 26); $fastbootDelayBox.Size = New-Object System.Drawing.Size(70, 25); $fastbootGroup.Controls.Add($fastbootDelayBox)
$fastbootStartButton = New-Object System.Windows.Forms.Button; $fastbootStartButton.Text = "START"; $fastbootStartButton.Size = New-Object System.Drawing.Size(90, 28); $fastbootStartButton.Location = New-Object System.Drawing.Point(230, 24); $fastbootGroup.Controls.Add($fastbootStartButton)
$fastbootStopButton = New-Object System.Windows.Forms.Button; $fastbootStopButton.Text = "STOP"; $fastbootStopButton.Size = New-Object System.Drawing.Size(90, 28); $fastbootStopButton.Location = New-Object System.Drawing.Point(330, 24); $fastbootStopButton.Enabled = $false; $fastbootGroup.Controls.Add($fastbootStopButton)
$fastbootInfoLabel = New-Object System.Windows.Forms.Label; $fastbootInfoLabel.Text = "If not in fastboot, the tool will reboot to bootloader via ADB."; $fastbootInfoLabel.Location = New-Object System.Drawing.Point(15, 58); $fastbootInfoLabel.Size = New-Object System.Drawing.Size(600, 20); $fastbootGroup.Controls.Add($fastbootInfoLabel)

$fastbootLogGroup = New-Object System.Windows.Forms.GroupBox; $fastbootLogGroup.Text = "Execution Logging"; $fastbootLogGroup.Location = New-Object System.Drawing.Point(10, 110); $fastbootLogGroup.Size = New-Object System.Drawing.Size(635, 440); $tabFastboot.Controls.Add($fastbootLogGroup)
$fastbootLogBox = New-Object System.Windows.Forms.RichTextBox; $fastbootLogBox.Location = New-Object System.Drawing.Point(15, 25); $fastbootLogBox.Size = New-Object System.Drawing.Size(605, 395); $fastbootLogBox.ReadOnly = $true; $fastbootLogBox.Font = New-Object System.Drawing.Font("Consolas", 9); $fastbootLogBox.ScrollBars = "Vertical"; $fastbootLogBox.WordWrap = $false; $fastbootLogGroup.Controls.Add($fastbootLogBox); $script:fastbootLogBox = $fastbootLogBox
# --- GroupBox: Execution ---
$executionGroup = New-Object System.Windows.Forms.GroupBox; $executionGroup.Text = "3. Execution & Logging"; $executionGroup.Location = New-Object System.Drawing.Point(10, 230); $executionGroup.Size = New-Object System.Drawing.Size(635, 320); $tabReboot.Controls.Add($executionGroup)
$startButton = New-Object System.Windows.Forms.Button; $startButton.Text = "Start Test"; $startButton.Font = New-Object System.Drawing.Font("Arial", 10, [System.Drawing.FontStyle]::Bold); $startButton.Location = New-Object System.Drawing.Point(15, 30); $startButton.Size = New-Object System.Drawing.Size(150, 35); $executionGroup.Controls.Add($startButton)
$stopButton = New-Object System.Windows.Forms.Button; $stopButton.Text = "Stop Test"; $stopButton.Font = New-Object System.Drawing.Font("Arial", 10, [System.Drawing.FontStyle]::Bold); $stopButton.Location = New-Object System.Drawing.Point(180, 30); $stopButton.Size = New-Object System.Drawing.Size(150, 35); $stopButton.Enabled = $false; $executionGroup.Controls.Add($stopButton)
$screenshotButton = New-Object System.Windows.Forms.Button; $screenshotButton.Text = "Screenshot"; $screenshotButton.Font = New-Object System.Drawing.Font("Arial", 10, [System.Drawing.FontStyle]::Bold); $screenshotButton.Location = New-Object System.Drawing.Point(345, 30); $screenshotButton.Size = New-Object System.Drawing.Size(150, 35); $executionGroup.Controls.Add($screenshotButton)
$logBox = New-Object System.Windows.Forms.RichTextBox; $logBox.Location = New-Object System.Drawing.Point(15, 75); $logBox.Size = New-Object System.Drawing.Size(605, 190); $logBox.ReadOnly = $true; $logBox.Font = New-Object System.Drawing.Font("Consolas", 9); $logBox.ScrollBars = "Vertical"; $logBox.WordWrap = $false; $executionGroup.Controls.Add($logBox); $script:logBox = $logBox; $script:adbLogBox = $logBox
$progressBar = New-Object System.Windows.Forms.ProgressBar; $progressBar.Location = New-Object System.Drawing.Point(15, 275); $progressBar.Size = New-Object System.Drawing.Size(605, 15); $progressBar.Style = "Continuous"; $executionGroup.Controls.Add($progressBar); $script:progressBar = $progressBar

# =================================================================================
# EVENT HANDLERS & UI LOGIC
# =================================================================================
function Set-UiState { param([bool]$isTestRunning)
    $deviceGroup.Enabled = -not $isTestRunning; $configGroup.Enabled = -not $isTestRunning
    $startButton.Enabled = (-not $isTestRunning) -and (-not $script:fastbootRunning); $stopButton.Enabled = $isTestRunning
    if($isTestRunning){ $startButton.Cursor = [System.Windows.Forms.Cursors]::WaitCursor } else { $startButton.Cursor = [System.Windows.Forms.Cursors]::Default }
    if ($fastbootStartButton) { $fastbootStartButton.Enabled = (-not $isTestRunning) -and (-not $script:fastbootRunning) }
    if ($fastbootStopButton) { $fastbootStopButton.Enabled = (-not $isTestRunning) -and $script:fastbootRunning }
}

function Get-SelectedDevices {
    $selected = @()
    foreach ($row in $deviceGrid.Rows) {
        if ($row.Cells["Use"].Value -eq $true) {
            $device = [string]$row.Cells["Device"].Value
            if (-not [string]::IsNullOrWhiteSpace($device)) { $selected += $device }
        }
    }
    return $selected
}

function Get-SelectedDeviceConfigs {
    $selected = @()
    foreach ($row in $deviceGrid.Rows) {
        if ($row.Cells["Use"].Value -eq $true) {
            $device = [string]$row.Cells["Device"].Value
            if ([string]::IsNullOrWhiteSpace($device)) { continue }
            $selected += [PSCustomObject]@{
                Device = $device
                RebootTimes = $row.Cells["RebootTimes"].Value
            }
        }
    }
    return $selected
}

function Get-RebootTimesValue {
    param(
        [object]$Value,
        [int]$DefaultValue
    )
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return $DefaultValue }
    $parsed = 0
    if (-not [int]::TryParse([string]$Value, [ref]$parsed)) { return $null }
    if ($parsed -lt 1 -or $parsed -gt 9999) { return $null }
    return $parsed
}

function Get-SelectedDeviceForAction {
    $devices = Get-SelectedDevices
    if ($devices.Count -eq 0) { return $null }
    if ($devices.Count -eq 1) { return $devices[0] }

    $selectForm = New-Object System.Windows.Forms.Form
    $selectForm.Text = "Select ADB Device"
    $selectForm.Size = New-Object System.Drawing.Size(360, 300)
    $selectForm.StartPosition = "CenterParent"
    $selectForm.FormBorderStyle = "FixedDialog"
    $selectForm.MaximizeBox = $false
    $selectForm.MinimizeBox = $false

    $listBox = New-Object System.Windows.Forms.ListBox
    $listBox.Location = New-Object System.Drawing.Point(15, 15)
    $listBox.Size = New-Object System.Drawing.Size(310, 200)
    [void]$listBox.Items.AddRange($devices)
    $listBox.SelectedIndex = 0
    $selectForm.Controls.Add($listBox)

    $okButton = New-Object System.Windows.Forms.Button
    $okButton.Text = "OK"
    $okButton.Location = New-Object System.Drawing.Point(80, 225)
    $okButton.Size = New-Object System.Drawing.Size(80, 30)
    $okButton.Add_Click({ $selectForm.DialogResult = [System.Windows.Forms.DialogResult]::OK; $selectForm.Close() })
    $selectForm.Controls.Add($okButton)
    $selectForm.AcceptButton = $okButton

    $cancelButton = New-Object System.Windows.Forms.Button
    $cancelButton.Text = "Cancel"
    $cancelButton.Location = New-Object System.Drawing.Point(180, 225)
    $cancelButton.Size = New-Object System.Drawing.Size(80, 30)
    $cancelButton.Add_Click({ $selectForm.DialogResult = [System.Windows.Forms.DialogResult]::Cancel; $selectForm.Close() })
    $selectForm.Controls.Add($cancelButton)
    $selectForm.CancelButton = $cancelButton

    $result = $selectForm.ShowDialog($script:mainForm)
    $selection = if ($result -eq [System.Windows.Forms.DialogResult]::OK) { [string]$listBox.SelectedItem } else { $null }
    $selectForm.Dispose()
    return $selection
}

function Save-DeviceScreenshot {
    param(
        [string]$AdbTarget,
        [string]$SavePath
    )

    $tempErr = [System.IO.Path]::GetTempFileName()
    try {
        $proc = Start-Process -FilePath "adb" -ArgumentList @("-s", $AdbTarget, "exec-out", "screencap", "-p") -NoNewWindow -Wait -PassThru -RedirectStandardOutput $SavePath -RedirectStandardError $tempErr
        $errText = ""
        if (Test-Path $tempErr) { $errText = Get-Content -Path $tempErr -Raw }
        $validFile = (Test-Path $SavePath) -and ((Get-Item $SavePath).Length -gt $script:CONFIG.MinScreenshotBytes)  # OPT_20250204
        if ($proc.ExitCode -ne 0 -or -not $validFile) {
            $remote = "/sdcard/adb_screencap_{0}.png" -f (Get-Date -Format "yyyyMMdd_HHmmss")
            $out1 = adb -s $AdbTarget shell "screencap -p $remote" 2>&1
            $out2 = adb -s $AdbTarget pull $remote $SavePath 2>&1
            adb -s $AdbTarget shell "rm $remote" 2>&1 | Out-Null
            $validFile = (Test-Path $SavePath) -and ((Get-Item $SavePath).Length -gt $script:CONFIG.MinScreenshotBytes)  # OPT_20250204
            if (-not $validFile) {
                return @{
                    Success = $false
                    Error = "ADB screenshot failed."
                    Details = ($errText + "`n" + ($out1 -join "`n") + "`n" + ($out2 -join "`n"))
                }
            }
        }
        return @{ Success = $true }
    } finally {
        if (Test-Path $tempErr) { Remove-Item $tempErr -ErrorAction SilentlyContinue }
    }
}

function Stop-AllDeviceJobs {
    foreach ($ctx in $script:deviceContexts) {
        if ($ctx.Job) {
            Stop-Job $ctx.Job -ErrorAction SilentlyContinue
            Remove-Job $ctx.Job -ErrorAction SilentlyContinue
            $ctx.Job = $null
        }
    }
}

function Test-AnyWifiSelected {
    param([string[]]$Devices)
    foreach ($device in $Devices) {
        if ($device -match ":") { return $true }
    }
    return $false
}

function Update-WifiVisibility {
    $selectedDevices = Get-SelectedDevices
    $hasWifi = Test-AnyWifiSelected -Devices $selectedDevices
    $wasVisible = $wifiSsidLabel.Visible
    $wifiSsidLabel.Visible = $hasWifi; $wifiSsidComboBox.Visible = $hasWifi; $refreshWifiButton.Visible = $hasWifi; $showAllSsidCheckBox.Visible = $hasWifi
    if ($hasWifi -and -not $wasVisible) { & $refreshWifiAction }
    if (-not $hasWifi) {
        $wifiSsidComboBox.Items.Clear()
        $wifiSsidComboBox.SelectedIndex = -1
    }
}

function Get-WlanProfiles {
    $profiles = @()
    try {
        $originalEncoding = [System.Console]::OutputEncoding
        [System.Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $output = netsh wlan show profiles
        [System.Console]::OutputEncoding = $originalEncoding

        foreach ($line in $output) {
            if ($line -match ":\s(.+)") {
                $profiles += $Matches[1].Trim()
            }
        }
    } catch {
        Write-Log "Error getting WLAN profiles: $_" -Color Red
    }
    return $profiles
}

function Show-AdbWifiConnectForm {
    $connectForm = New-Object System.Windows.Forms.Form
    $connectForm.Text = "Connect to ADB via Wi-Fi"
    $connectForm.Size = New-Object System.Drawing.Size(420, 340)
    $connectForm.StartPosition = "CenterParent"
    $connectForm.FormBorderStyle = "FixedDialog"
    $connectForm.MaximizeBox = $false
    $connectForm.MinimizeBox = $false

    # --- Wi-Fi Switching Group ---
    $wifiGroup = New-Object System.Windows.Forms.GroupBox
    $wifiGroup.Text = "1. (Optional) Switch PC Wi-Fi Network"
    $wifiGroup.Location = New-Object System.Drawing.Point(10, 10)
    $wifiGroup.Size = New-Object System.Drawing.Size(385, 90)
    $connectForm.Controls.Add($wifiGroup)

    $wifiProfileLabel = New-Object System.Windows.Forms.Label
    $wifiProfileLabel.Text = "Saved Profile:"
    $wifiProfileLabel.Location = New-Object System.Drawing.Point(15, 35)
    $wifiProfileLabel.Size = New-Object System.Drawing.Size(90, 20)
    $wifiGroup.Controls.Add($wifiProfileLabel)

    $wifiProfileComboBox = New-Object System.Windows.Forms.ComboBox
    $wifiProfileComboBox.DropDownStyle = "DropDownList"
    $wifiProfileComboBox.Location = New-Object System.Drawing.Point(110, 32)
    $wifiProfileComboBox.Size = New-Object System.Drawing.Size(170, 25)
    $wifiGroup.Controls.Add($wifiProfileComboBox)

    $switchWifiButton = New-Object System.Windows.Forms.Button
    $switchWifiButton.Text = "Switch"
    $switchWifiButton.Location = New-Object System.Drawing.Point(290, 31)
    $switchWifiButton.Size = New-Object System.Drawing.Size(80, 25)
    $wifiGroup.Controls.Add($switchWifiButton)

    # --- ADB Connect Group ---
    $adbGroup = New-Object System.Windows.Forms.GroupBox
    $adbGroup.Name = "adbGroup"
    $adbGroup.Text = "2. Connect to Device"
    $adbGroup.Location = New-Object System.Drawing.Point(10, 110)
    $adbGroup.Size = New-Object System.Drawing.Size(385, 140)
    $connectForm.Controls.Add($adbGroup)

    $ipLabel = New-Object System.Windows.Forms.Label
    $ipLabel.Text = "Device IP Address:"
    $ipLabel.Location = New-Object System.Drawing.Point(15, 35)
    $ipLabel.Size = New-Object System.Drawing.Size(120, 20)
    $adbGroup.Controls.Add($ipLabel)

    $ipTextBox = New-Object System.Windows.Forms.TextBox
    $ipTextBox.Name = "ipTextBox"
    $ipTextBox.Location = New-Object System.Drawing.Point(145, 33)
    $ipTextBox.Size = New-Object System.Drawing.Size(150, 25)
    $adbGroup.Controls.Add($ipTextBox)

    $portLabel = New-Object System.Windows.Forms.Label
    $portLabel.Text = "Port:"
    $portLabel.Location = New-Object System.Drawing.Point(15, 70)
    $portLabel.Size = New-Object System.Drawing.Size(120, 20)
    $adbGroup.Controls.Add($portLabel)

    $portTextBox = New-Object System.Windows.Forms.TextBox
    $portTextBox.Name = "portTextBox"
    $portTextBox.Location = New-Object System.Drawing.Point(145, 68)
    $portTextBox.Size = New-Object System.Drawing.Size(80, 25)
    $portTextBox.Text = "8888"
    $adbGroup.Controls.Add($portTextBox)
    
    $commonPortLabel = New-Object System.Windows.Forms.Label
    $commonPortLabel.Text = "(Common: 5555, 8888)"
    $commonPortLabel.ForeColor = [System.Drawing.Color]::Gray
    $commonPortLabel.Location = New-Object System.Drawing.Point(235, 73)
    $commonPortLabel.Size = New-Object System.Drawing.Size(140, 20)
    $adbGroup.Controls.Add($commonPortLabel)

    $connectButton = New-Object System.Windows.Forms.Button
    $connectButton.Text = "Connect ADB"
    $connectButton.Location = New-Object System.Drawing.Point(15, 100)
    $connectButton.Size = New-Object System.Drawing.Size(120, 30)
    $adbGroup.Controls.Add($connectButton)

    # --- Main Buttons ---
    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Text = "Close"
    $closeButton.Location = New-Object System.Drawing.Point(295, 265)
    $closeButton.Size = New-Object System.Drawing.Size(100, 30)
    $connectForm.Controls.Add($closeButton)
    $connectForm.CancelButton = $closeButton
    $connectForm.AcceptButton = $connectButton

    # --- Event Handlers ---
    $connectForm.Add_Load({
        $wifiProfiles = Get-WlanProfiles
        if ($wifiProfiles.Count -gt 0) {
            $wifiProfileComboBox.Items.AddRange($wifiProfiles)
        }
    })

    $switchWifiButton.Add_Click({
        $selectedProfile = $wifiProfileComboBox.SelectedItem
        if ([string]::IsNullOrWhiteSpace($selectedProfile)) {
            [System.Windows.Forms.MessageBox]::Show("Please select a Wi-Fi profile to switch to.", "No Profile Selected", "OK", "Warning")
            return
        }
        Write-Log "Attempting to switch PC Wi-Fi to '$selectedProfile'..."
        $output = netsh wlan connect name="$selectedProfile" 2>&1
        $logOutput = $output -join "`n"
        Write-Log "Netsh response: $logOutput"
        if ($logOutput -match "Connection request was completed successfully") {
            [System.Windows.Forms.MessageBox]::Show("Successfully sent connection request for '$selectedProfile'.`nPlease wait a moment for the connection to establish.", "Success", "OK", "Information")
        } else {
            [System.Windows.Forms.MessageBox]::Show("Failed to switch Wi-Fi profile.`nError: $logOutput", "Error", "OK", "Error")
        }
    })

    $connectButton.Add_Click({
        param($evtSender, $e)
        $form = $evtSender.FindForm()
        if (-not $form) { return }

        $ipTextBox = $form.Controls["adbGroup"].Controls["ipTextBox"]
        $portTextBox = $form.Controls["adbGroup"].Controls["portTextBox"]

        if ([string]::IsNullOrWhiteSpace($ipTextBox.Text) -or [string]::IsNullOrWhiteSpace($portTextBox.Text)) {
            [System.Windows.Forms.MessageBox]::Show("Please enter both an IP address and a port.", "Error", "OK", "Error")
            return
        }

        $ip = $ipTextBox.Text.Trim()
        $port = $portTextBox.Text.Trim()
        $deviceTarget = "$($ip):$($port)"
        Write-Log "Attempting to connect to $deviceTarget..."
        
        $connectOutput = adb connect $deviceTarget 2>&1
        Write-Log "ADB Response: $($connectOutput -join "`n")"

        if ($connectOutput -match "connected to" -or $connectOutput -match "already connected to") {
             Write-Log "Connection successful." -Color Green
             $form.Close()
             [System.Windows.Forms.MessageBox]::Show("Successfully connected to $deviceTarget`n`nRefreshing device list...", "Success", "OK", "Information")
             & $refreshDevicesAction
        } else {
             Write-Log "Connection failed." -Color Red
             [System.Windows.Forms.MessageBox]::Show("Failed to connect to $deviceTarget.`n`nPlease check the IP/port and network, and that ADB over Wi-Fi is on.", "Connection Failed", "OK", "Error")
        }
    })

    $closeButton.Add_Click({ 
        param($evtSender, $e)
        $evtSender.FindForm().Close() 
    })

    $connectForm.ShowDialog($script:mainForm) | Out-Null
    $connectForm.Dispose()
}

$refreshDevicesAction = {
    Write-Log "Scanning for ADB devices..."
    $deviceGrid.SuspendLayout()
    try {
        if ($deviceGrid.Columns.Count -eq 0) {
            Write-Log "Device grid has no columns. Rebuilding grid..." -Color Orange
            Reset-DeviceGrid
            if ($deviceGrid.Columns.Count -eq 0) {
                Write-Log "Device grid rebuild failed. Skipping device refresh to avoid UI errors." -Color Red
                return
            }
        }
        $previousConfig = @{}
        foreach ($row in $deviceGrid.Rows) {
            $device = [string]$row.Cells["Device"].Value
            if (-not [string]::IsNullOrWhiteSpace($device)) {
                $previousConfig[$device] = @{
                    Use = ($row.Cells["Use"].Value -eq $true)
                    RebootTimes = $row.Cells["RebootTimes"].Value
                }
            }
        }
        $deviceGrid.Rows.Clear()
        $devices = Get-AdbDevices
        if ($devices.Count -gt 0) { 
            foreach ($device in $devices) {
                $use = $false
                $times = $rebootTimesNumeric.Value
                if ($previousConfig.ContainsKey($device)) {
                    $use = $previousConfig[$device].Use
                    $times = if ($previousConfig[$device].RebootTimes) { $previousConfig[$device].RebootTimes } else { $rebootTimesNumeric.Value }
                }
                try {
                    [void]$deviceGrid.Rows.Add($use, $device, $times)
                } catch {
                    Write-Log "Failed to add device row for '$device': $_" -Color Red
                }
            }
            $anySelected = $false
            foreach ($row in $deviceGrid.Rows) {
                if ($row.Cells["Use"].Value -eq $true) { $anySelected = $true; break }
            }
            if (-not $anySelected -and $deviceGrid.Rows.Count -gt 0) { $deviceGrid.Rows[0].Cells["Use"].Value = $true }
            $deviceListText = ($devices | ForEach-Object { $_ }) -join ", "
            Write-Log "Found $($devices.Count) device(s): $deviceListText" -Color Green 
        } else { 
            Write-Log "No ADB devices found." -Color Red
            $result = [System.Windows.Forms.MessageBox]::Show("No ADB devices found.`n`nWould you like to connect to a device via Wi-Fi?", "ADB Wi-Fi Connection", "YesNo", "Question")
            if ($result -eq "Yes") {
                Show-AdbWifiConnectForm
            }
        }
    } finally {
        $deviceGrid.ResumeLayout()
        $deviceGrid.Invalidate()
        $deviceGrid.Refresh()
    }
    Update-WifiVisibility
}
$refreshDevicesButton.Add_Click($refreshDevicesAction)
$refreshWifiAction = {
    $showAll = $showAllSsidCheckBox.Checked
    $logMessage = if ($showAll) { "Scanning for all Wi-Fi networks..." } else { "Scanning for Wi-Fi networks starting with NW_..." }
    Write-Log -Message $logMessage
    
    $wifiSsidComboBox.Items.Clear()
    $ssids = Get-AvailableSsids -ShowAll $showAll
    if ($ssids.Count -gt 0) {
        $wifiSsidComboBox.Items.AddRange($ssids)
        $wifiSsidComboBox.SelectedIndex = 0
        $foundMsg = if ($showAll) { "Found $($ssids.Count) SSID(s)." } else { "Found $($ssids.Count) NW_ SSID(s)." }
        Write-Log -Message $foundMsg -Color Green
    } else {
        $notFoundMsg = if ($showAll) { "No Wi-Fi networks found." } else { "No NW_ SSIDs found." }
        Write-Log -Message $notFoundMsg -Color Orange
    }
}
$refreshWifiButton.Add_Click($refreshWifiAction)

$showAllSsidCheckBox.Add_CheckedChanged({ & $refreshWifiAction })

$pingEnabledCheckBox.Add_CheckedChanged({
    $pingIpLabel.Enabled = $pingEnabledCheckBox.Checked
    $pingIpTextBox.Enabled = $pingEnabledCheckBox.Checked
})
$mainForm.Add_Load({
    Write-Log "Application started. Please select device(s)."
    & $refreshDevicesAction
})
$mainForm.Add_FormClosing({
    param($evtSender, $e)
    if ($script:testState -eq "RUNNING" -or $script:fastbootRunning) {
        $result = [System.Windows.Forms.MessageBox]::Show("A test is currently running. Are you sure you want to exit?", "Confirm Exit", "YesNo", "Warning")
        if ($result -eq "No") { 
            $e.Cancel = $true 
        } else { 
            Stop-AllDeviceJobs
            if ($script:fastbootRunning) {
                $script:fastbootRunning = $false
                $fastbootTimer.Stop()
            }
        }
    }
})

# =================================================================================
#  CORE STATE MACHINE & JOB MANAGEMENT (RE-ARCHITECTED)
# =================================================================================

$jobTimer = New-Object System.Windows.Forms.Timer
$jobTimer.Interval = $script:CONFIG.JobTimerIntervalMs  # OPT_20250204

$jobTimer.Add_Tick({
    switch ($script:testState) {
        "IDLE" { }
        "RUNNING" {
            for ($i = 0; $i -lt $script:deviceContexts.Count; $i++) {
                $ctx = $script:deviceContexts[$i]
                if (-not $ctx) { continue }

                switch ($ctx.State) {
                    "STARTING_DEVICE" {
                        $ctx.CurrentCycle = 0
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Starting device test. Reboot Times: $($ctx.RebootTimes)" -Color "Magenta"
                        $ctx.State = "STARTING_CYCLE"
                    }
                    "STARTING_CYCLE" {
                        $ctx.CurrentCycle++
                        if ($ctx.CurrentCycle -gt $ctx.RebootTimes) { $ctx.State = "DEVICE_COMPLETE"; break }
                        Write-DeviceLog -Device $ctx.DeviceId -Message "===============================================" -Color "Magenta"
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Cycle $($ctx.CurrentCycle) / $($ctx.RebootTimes)" -Color "Magenta"
                        Write-DeviceLog -Device $ctx.DeviceId -Message "===============================================" -Color "Magenta"
                        $ctx.State = "MONITORING"
                    }
                    "MONITORING" {
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Starting monitoring period of $($script:testParams.CycleDelay) seconds before next reboot."
                        $ctx.Job = Start-Job -ScriptBlock { param($delay) Start-Sleep -Seconds $delay } -ArgumentList $script:testParams.CycleDelay
                        $ctx.State = "WAITING_MONITOR"
                    }
                    "WAITING_MONITOR" {
                        if ($ctx.Job -and $ctx.Job.State -eq 'Completed') {
                            Remove-Job $ctx.Job; $ctx.Job = $null
                            $ctx.State = "REBOOTING"
                        }
                    }
                    "REBOOTING" {
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Proceeding to reboot device..."
                        adb -s $ctx.AdbTarget reboot | Out-Null
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Reboot command sent. Waiting for reconnect..."
                        $ctx.ReconnectElapsedTime = 0
                        $ctx.AdbConnectElapsedTime = 0
                        if ($ctx.CurrentCycle -ge $ctx.RebootTimes) { $ctx.State = "DEVICE_COMPLETE" }
                        else { $ctx.State = if ($ctx.IsWifiMode) { "RECONNECTING_WIFI" } else { "RECONNECTING_USB" } }
                    }
                    "RECONNECTING_WIFI" {
                        $ctx.ReconnectElapsedTime += $jobTimer.Interval / 1000
                        if ($ctx.ReconnectElapsedTime -gt $script:CONFIG.WifiReconnectTimeoutSec) { Write-DeviceLog -Device $ctx.DeviceId -Message "WiFi reconnect TIMEOUT." -Color "Red"; $script:stopReason = "Failed"; $script:testState = "STOPPING"; break }  # OPT_20250204

                        $cur = Get-CurrentSsid-Netsh
                        $currentSsid = if ([string]::IsNullOrWhiteSpace($cur)) { "Not Connected" } else { $cur }
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Waiting for connection to '$($script:testParams.WifiSsid)'... Current is: $currentSsid"
                        
                        if ($cur -eq $script:testParams.WifiSsid) {
                            Write-DeviceLog -Device $ctx.DeviceId -Message "Correct WiFi ($($script:testParams.WifiSsid)) is connected (SSID found). SUCCESS" -Color "Green"
                            
                            if ($script:testParams.WifiSsid -notmatch "^NW_") {
                                Write-DeviceLog -Device $ctx.DeviceId -Message "Non-NW_ SSID detected. Waiting $($script:CONFIG.PostWifiDelaySec) seconds before attempting ADB connect..." -Color "Blue"  # OPT_20250204
                                $ctx.State = "POST_WIFI_DELAY"
                            } else {
                                $ctx.State = "CONNECTING_ADB"
                            }
                            break
                        }
                        
                        netsh wlan connect name="$($script:testParams.WifiSsid)" > $null
                    }
                    "POST_WIFI_DELAY" {
                        $ctx.Job = Start-Job -ScriptBlock { param($delay) Start-Sleep -Seconds $delay } -ArgumentList $script:CONFIG.PostWifiDelaySec  # OPT_20250204
                        $ctx.State = "WAITING_POST_WIFI_DELAY"
                    }
                    "WAITING_POST_WIFI_DELAY" {
                        if ($ctx.Job -and $ctx.Job.State -eq 'Completed') {
                            Remove-Job $ctx.Job; $ctx.Job = $null
                            $ctx.State = "CONNECTING_ADB"
                        }
                    }
                    "RECONNECTING_USB" {
                        $ctx.ReconnectElapsedTime += $jobTimer.Interval / 1000
                        if ($ctx.ReconnectElapsedTime -gt $script:CONFIG.UsbReconnectTimeoutSec) { Write-DeviceLog -Device $ctx.DeviceId -Message "USB reconnect TIMEOUT." -Color "Red"; $script:stopReason = "Failed"; $script:testState = "STOPPING"; break }  # OPT_20250204
                        $state = adb -s $ctx.InitialTarget get-state 2>$null
                        if ($state -match "device") {
                            Write-DeviceLog -Device $ctx.DeviceId -Message "USB device reconnected. SUCCESS" -Color "Green"
                            $ctx.AdbTarget = $ctx.InitialTarget
                            $ctx.State = "SEARCHING_POST_REBOOT"
                        }
                    }
                    "CONNECTING_ADB" {
                        if ($ctx.AdbConnectElapsedTime -eq 0) {
                             Write-DeviceLog -Device $ctx.DeviceId -Message "Connecting ADB to $($ctx.InitialTarget)..."
                             adb connect $ctx.InitialTarget > $null
                        }
                        $ctx.AdbConnectElapsedTime += $jobTimer.Interval / 1000
                        if ($ctx.AdbConnectElapsedTime -gt $script:CONFIG.AdbConnectTimeoutSec) {  # OPT_20250204
                            Write-DeviceLog -Device $ctx.DeviceId -Message "ADB WiFi connect TIMEOUT. Skipping this device for remaining cycles." -Color "Red"
                            $ctx.FailureReason = "ADB WiFi connect TIMEOUT"
                            $ctx.State = "FAILED"
                            break
                        }

                        $state = adb -s $ctx.InitialTarget get-state 2>$null
                        if ($state -match "device") {
                            Write-DeviceLog -Device $ctx.DeviceId -Message "ADB WiFi connect to $($ctx.InitialTarget) OK. SUCCESS" -Color "Green"
                            $ctx.AdbTarget = $ctx.InitialTarget
                            $ctx.State = "SEARCHING_POST_REBOOT"
                        }
                    }
                    "SEARCHING_POST_REBOOT" {
                        if ($script:testParams.AutoScreenshot) {
                            if (-not (Test-Path $script:logsDir)) { New-Item -ItemType Directory -Path $script:logsDir | Out-Null }  # OPT_20250204
                            $safeDevice = ($ctx.DeviceId -replace "[:\\\/]", "_")
                            $shotPath = Join-Path -Path $script:logsDir -ChildPath ("auto_screencap_{0}_c{1}_{2}.png" -f $safeDevice, $ctx.CurrentCycle, (Get-Date -Format "yyyyMMdd_HHmmss"))  # OPT_20250204
                            Write-DeviceLog -Device $ctx.DeviceId -Message "Capturing screenshot to $shotPath..."
                            $shotResult = Save-DeviceScreenshot -AdbTarget $ctx.AdbTarget -SavePath $shotPath
                            if ($shotResult.Success) {
                                Write-DeviceLog -Device $ctx.DeviceId -Message "Screenshot saved: $shotPath" -Color "Green"
                            } else {
                                Write-DeviceLog -Device $ctx.DeviceId -Message "Screenshot failed: $($shotResult.Details)" -Color "Red"
                            }
                        }

                        if (-not [string]::IsNullOrWhiteSpace($script:testParams.LogcatKeyword)) {
                            Write-DeviceLog -Device $ctx.DeviceId -Message "ADB reconnected. Searching logcat for keywords from boot..."
                            
                            $keywords = [regex]::Split($script:testParams.LogcatKeyword, ',(?=(?:[^\"]*\"[^\"]*\")*[^\"]*$') | ForEach-Object { 
                                $_.Trim().Trim('"')
                            } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

                            if ($keywords.Count -gt 0) {
                                Write-DeviceLog -Device $ctx.DeviceId -Message "Searching for: '$($keywords -join ", ")'..."
                                
                                $originalEncoding = [System.Console]::OutputEncoding
                                [System.Console]::OutputEncoding = [System.Text.Encoding]::UTF8
                                $logcatOutput = adb -s $ctx.AdbTarget logcat -d -t $($script:CONFIG.LogcatMaxLines) 2>&1  # OPT_20250204 - Added line limit
                                [System.Console]::OutputEncoding = $originalEncoding

                                if ($logcatOutput -match 'error: no devices/emulators found' -or $logcatOutput -match 'error: more than one device/emulator') {
                                    Write-DeviceLog -Device $ctx.DeviceId -Message "ADB Error during logcat retrieval:" -Color Red
                                    foreach($line in $logcatOutput) { Write-DeviceLog -Device $ctx.DeviceId -Message "  $line" -Color Red }
                                } else {
                                    $foundLines = $logcatOutput | Select-String -Pattern $keywords -SimpleMatch
                                    if ($foundLines) {
                                        Write-DeviceLog -Device $ctx.DeviceId -Message "--> Keyword(s) FOUND in logcat after reboot." -Color "Green"
                                        $linesToLog = $foundLines | Select-Object -First 10
                                        foreach ($line in $linesToLog) { Write-DeviceLog -Device $ctx.DeviceId -Message "  [LOGCAT] $line" }
                                    } else { Write-DeviceLog -Device $ctx.DeviceId -Message "--> No specified keywords were found in logcat after reboot." }
                                }
                            }
                        }
                        
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Clearing logcat for the next cycle's monitoring."
                        adb -s $ctx.AdbTarget logcat -c | Out-Null
                        
                        $ctx.State = if ($script:testParams.EnablePing) { "START_PINGING" } else { "CYCLE_COMPLETE" }
                    }
                    "START_PINGING" {
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Pinging device for up to $($script:CONFIG.MaxPingAttempts) attempts..."  # OPT_20250204
                        $ctx.Job = Start-Job -ScriptBlock {
                            param($adbTarget, $pingIp, $maxAttempts)  # OPT_20250204 - Added maxAttempts param
                            $logEntries = @()
                            for ($p = 1; $p -le $maxAttempts; $p++) {
                                $logEntries += "  Ping attempt #$p to $pingIp..."
                                $raw = adb -s $adbTarget shell "ping -c 1 $pingIp" 2>&1
                                foreach ($line in $raw) { $logEntries += "    [PING]: $line" }
                                if (($raw -join "`n") -match "1\s+received") {
                                    return @{ Success = $true; Logs = $logEntries }
                                }
                                if ($p -lt $maxAttempts) { Start-Sleep -Seconds 1 }  # OPT_20250204
                            }
                            return @{ Success = $false; Logs = $logEntries }
                        } -ArgumentList $ctx.AdbTarget, $script:testParams.PingIp, $script:CONFIG.MaxPingAttempts  # OPT_20250204
                        
                        $ctx.State = "WAITING_PING"
                    }
                    "WAITING_PING" {
                        if ($ctx.Job -and $ctx.Job.State -ne 'Running') {
                            $result = Receive-Job $ctx.Job
                            if ($result.Logs) {
                                foreach($log in $result.Logs) { Write-DeviceLog -Device $ctx.DeviceId -Message $log -Color "Gray" }
                            }
                            Remove-Job $ctx.Job; $ctx.Job = $null
                            
                            if ($result.Success) {
                                Write-DeviceLog -Device $ctx.DeviceId -Message "Ping SUCCESS." -Color "Green"
                                $ctx.State = "CYCLE_COMPLETE"
                            } else {
                                Write-DeviceLog -Device $ctx.DeviceId -Message "Ping FAILED after $($script:CONFIG.MaxPingAttempts) tries. Continuing to next cycle." -Color "Red"  # OPT_20250204
                                $ctx.State = "CYCLE_COMPLETE"
                            }
                        }
                    }
                    "CYCLE_COMPLETE" {
                        $ctx.State = "STARTING_CYCLE"
                    }
                    "DEVICE_COMPLETE" {
                        Write-DeviceLog -Device $ctx.DeviceId -Message "Device test completed." -Color "Blue"
                        $ctx.State = "COMPLETED"
                    }
                    "FAILED" { }
                    "COMPLETED" { }
                }

                if ($script:testState -ne "RUNNING") { break }
            }

            if ($script:testState -eq "RUNNING") {
                $allCompleted = $true
                foreach ($ctx in $script:deviceContexts) {
                    if ($ctx.State -ne "COMPLETED" -and $ctx.State -ne "FAILED") { $allCompleted = $false; break }
                }
                if ($allCompleted -and $script:deviceContexts.Count -gt 0) {
                    $script:stopReason = "Completed"
                    $script:testState = "STOPPING"
                }
            }
        }
        "STOPPING" {
            $stopLabel = switch ($script:stopReason) {
                "Completed" { "TEST COMPLETED" }
                "Manual" { "TEST STOPPED (MANUAL)" }
                "Failed" { "TEST STOPPED (FAILURE)" }
                default { "TEST STOPPED" }
            }
            Write-Log -Message "======= $stopLabel ======" -Color "Blue"
            Stop-AllDeviceJobs
            
            if ($script:anyWifiSelected -and $script:wasWifiAutoConnect) {
                Write-Log "Restoring Wi-Fi profile '$($script:testParams.WifiSsid)' to connect automatically..."
                netsh wlan set profileparameter name="$($script:testParams.WifiSsid)" connectionmode=auto | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Log "  -> Successfully restored autoconnect setting." -Color "Green"
                } else {
                    Write-Log "  -> Failed to restore autoconnect setting. Please check manually." -Color "Red"
                }
            }

            $jobTimer.Stop()
            Set-UiState -isTestRunning $false
            $script:testState = "IDLE"
            $script:stopReason = ""
        }
    }
})

$fastbootTimer = New-Object System.Windows.Forms.Timer
$fastbootTimer.Interval = 1000
$fastbootTimer.Add_Tick({
    if (-not $script:fastbootRunning) { return }

    $fastbootDevices = & fastboot devices 2>$null
    $hasFastboot = $false
    if ($fastbootDevices) {
        $text = ($fastbootDevices -join "`n").Trim()
        if (-not [string]::IsNullOrWhiteSpace($text)) { $hasFastboot = $true }
    }

    if (-not $hasFastboot) {
        Write-Log "FASTBOOT: Not in fastboot, rebooting via adb..." -TargetLogBox $script:fastbootLogBox
        & adb reboot bootloader
        $fastbootTimer.Interval = 1000
        return
    }

    $script:fastbootCycle++
    Write-Log ("FASTBOOT: fastboot reboot-bootloader #{0}" -f $script:fastbootCycle) -TargetLogBox $script:fastbootLogBox
    & fastboot reboot-bootloader
    $fastbootTimer.Interval = [int]($fastbootDelayBox.Value * 1000)
})

# =================================================================================
# START / STOP BUTTON LOGIC
# =================================================================================

$startButton.Add_Click({
    if ($script:fastbootRunning) { 
        [System.Windows.Forms.MessageBox]::Show("Fastboot stress is running. Please stop it first.", "Busy", "OK", "Warning")
        return
    }
    $selectedConfigs = Get-SelectedDeviceConfigs
    if ($selectedConfigs.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show("Please select at least one ADB device.", "Error", "OK", "Error"); return }
    $script:anyWifiSelected = Test-AnyWifiSelected -Devices ($selectedConfigs | ForEach-Object { $_.Device })
    if ($script:anyWifiSelected -and $wifiSsidComboBox.SelectedItem -eq $null) { [System.Windows.Forms.MessageBox]::Show("Please select a Wi-Fi SSID.", "Error", "OK", "Error"); return }

    $deviceContexts = @()
    foreach ($config in $selectedConfigs) {
        $rebootTimesValue = Get-RebootTimesValue -Value $config.RebootTimes -DefaultValue $rebootTimesNumeric.Value
        if ($null -eq $rebootTimesValue) {
            [System.Windows.Forms.MessageBox]::Show("Invalid Reboot Times for device: $($config.Device). Please enter a number between 1 and 9999.", "Error", "OK", "Error")
            return
        }
        $deviceContexts += @{
            DeviceId = $config.Device
            InitialTarget = $config.Device
            AdbTarget = $config.Device
            IsWifiMode = ($config.Device -match ":")
            RebootTimes = $rebootTimesValue
            CurrentCycle = 0
            State = "STARTING_DEVICE"
            Job = $null
            ReconnectElapsedTime = 0
            AdbConnectElapsedTime = 0
        }
    }
    
    Set-UiState -isTestRunning $true
    $logBox.Clear()
    if (-not (Test-Path $script:logsDir)) { New-Item -ItemType Directory -Path $script:logsDir | Out-Null }  # OPT_20250204
    $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $script:logFilePath = Join-Path -Path $script:logsDir -ChildPath "reboot_gui_$stamp.txt"  # OPT_20250204
    Write-Log -Message "======= TEST STARTED ======" -Color "Blue"
    $deviceSummary = $deviceContexts | ForEach-Object { "$($_.DeviceId)=$($_.RebootTimes)" }
    Write-Log -Message "Selected devices: $($deviceSummary -join ", ")"
    
    $script:testParams = @{
        WifiSsid      = $(if($script:anyWifiSelected){ $wifiSsidComboBox.SelectedItem } else { "" })
        PingIp        = $pingIpTextBox.Text
        EnablePing    = $pingEnabledCheckBox.Checked
        LogcatKeyword = $logcatKeywordTextBox.Text
        CycleDelay    = $cycleDelayNumeric.Value
        AutoScreenshot = $autoScreenshotCheckBox.Checked
    }

    $script:deviceContexts = $deviceContexts
    $script:stopReason = ""
    $script:wasWifiAutoConnect = $false
    if ($script:anyWifiSelected) {
        try {
            Write-Log "Checking autoconnect setting for '$($script:testParams.WifiSsid)'..."
            $profileOutput = netsh wlan show profile name="$($script:testParams.WifiSsid)"
            if ($profileOutput | Select-String -Pattern "Connection mode\s*:\s*Connect automatically" -Quiet) {
                $script:wasWifiAutoConnect = $true
                Write-Log "  -> Profile is set to connect automatically. This will be restored." -Color "Gray"
            } else {
                Write-Log "  -> Profile is not set to connect automatically." -Color "Gray"
            }
        } catch {
            Write-Log "Could not retrieve Wi-Fi profile '$($script:testParams.WifiSsid)'. Cannot restore autoconnect setting." -Color "Orange"
        }
    }
    
    $script:testState = "RUNNING"
    $jobTimer.Start()
})

$stopButton.Add_Click({
    $script:stopReason = "Manual"
    $script:testState = "STOPPING"
})

$fastbootStartButton.Add_Click({
    if ($script:fastbootRunning) { return }
    if ($script:testState -eq "RUNNING") {
        [System.Windows.Forms.MessageBox]::Show("ADB test is running. Please stop it first.", "Busy", "OK", "Warning")
        return
    }

    $script:fastbootRunning = $true
    $script:fastbootCycle = 0
    if (-not (Test-Path $script:logsDir)) { New-Item -ItemType Directory -Path $script:logsDir | Out-Null }  # OPT_20250204
    $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $script:logFilePath = Join-Path -Path $script:logsDir -ChildPath "fastboot_gui_$stamp.txt"  # OPT_20250204
    if ($script:fastbootLogBox) { $script:fastbootLogBox.Clear() }
    Write-Log -Message "======= FASTBOOT TEST STARTED ======" -Color "Blue" -TargetLogBox $script:fastbootLogBox
    $fastbootTimer.Interval = 1000
    $fastbootTimer.Start()
    Set-UiState -isTestRunning $false
})

$fastbootStopButton.Add_Click({
    if (-not $script:fastbootRunning) { return }
    $script:fastbootRunning = $false
    $fastbootTimer.Stop()
    Write-Log -Message "======= FASTBOOT TEST STOPPED ======" -Color "Blue" -TargetLogBox $script:fastbootLogBox
    Set-UiState -isTestRunning $false
})

$screenshotButton.Add_Click({
    $device = Get-SelectedDeviceForAction
    if ([string]::IsNullOrWhiteSpace($device)) {
        [System.Windows.Forms.MessageBox]::Show("Please select an ADB device first.", "No Device Selected", "OK", "Warning")
        return
    }

    $safeDevice = ($device -replace "[:\\\/]", "_")
    $defaultName = "screencap_{0}_{1}.png" -f $safeDevice, (Get-Date -Format "yyyyMMdd_HHmmss")
    $defaultDir = $script:logsDir  # OPT_20250204
    if (-not (Test-Path $defaultDir)) { New-Item -ItemType Directory -Path $defaultDir | Out-Null }

    $saveDialog = New-Object System.Windows.Forms.SaveFileDialog
    $saveDialog.Filter = "PNG Image (*.png)|*.png"
    $saveDialog.Title = "Save Screenshot"
    $saveDialog.InitialDirectory = $defaultDir
    $saveDialog.FileName = $defaultName
    if ($saveDialog.ShowDialog($script:mainForm) -ne [System.Windows.Forms.DialogResult]::OK) { return }

    Write-Log "Capturing screenshot from $device..."
    $result = Save-DeviceScreenshot -AdbTarget $device -SavePath $saveDialog.FileName
    if ($result.Success) {
        Write-Log "Screenshot saved: $($saveDialog.FileName)" -Color Green
        [System.Windows.Forms.MessageBox]::Show("Screenshot saved:`n$($saveDialog.FileName)", "Success", "OK", "Information")
    } else {
        Write-Log "Screenshot failed: $($result.Details)" -Color Red
        [System.Windows.Forms.MessageBox]::Show("Screenshot failed.`n`n$($result.Error)", "Error", "OK", "Error")
    }
})

# =================================================================================
# SHOW THE FORM
# =================================================================================
$mainForm.ShowDialog() | Out-Null
if ($jobTimer) { $jobTimer.Dispose() }
if ($fastbootTimer) { $fastbootTimer.Dispose() }
if ($mainForm) { $mainForm.Dispose() }
