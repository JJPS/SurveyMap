# wifimap.ps1
# Script unificado de configuración y medición de cobertura WiFi en centros educativos.
# Detecta automáticamente los adaptadores WiFi disponibles, fuerza banda 5 GHz
# en el adaptador elegido y guía al técnico por las 5 posiciones fijas de cada aula.
# Requiere permisos de administrador (necesario para gestionar adaptadores).

#Requires -RunAsAdministrator

# ============================================
# PREREQUISITOS
# ============================================
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $scriptDir) { $scriptDir = (Get-Location).Path }

$wifiInfoViewExe = "$scriptDir\WiFiInfoView\WifiInfoView.exe"
if (-not (Test-Path $wifiInfoViewExe)) {
    Write-Host "❌ ERROR: No se encuentra WifiInfoView.exe en '$scriptDir\WiFiInfoView\'" -ForegroundColor Red
    Write-Host "   Descárgalo desde https://www.nirsoft.net/utils/wifi_information_view.html"
    Write-Host "   y colócalo en: $scriptDir\WiFiInfoView\"
    exit 1
}

$configPath = "$scriptDir\config.json"

# ============================================
# PARÁMETROS FIJOS
# ============================================
$wifiConnectTimeout   = 70   # segundos máximo para asociación + DHCP
$postConnectWait      = 3    # segundos de estabilización tras conectar
$pausaEntrePosiciones = 1    # segundos de espera antes de lanzar cada medición

$posicionesCobertura = @(
    "EsquinaDerechaEntrada",
    "EsquinaIzquierdaEntrada",
    "EsquinaIzquierdaFondo",
    "EsquinaDerechaFondo",
    "CentroAula"
)

# ============================================
# FUNCIÓN: DETECTAR Y SELECCIONAR ADAPTADOR WiFi
# Si hay uno solo lo usa directamente.
# Si hay varios, pide al técnico que elija y deshabilita los demás.
# Devuelve @{ Elegido = "nombre"; Deshabilitados = @(...) }
# ============================================
function Select-WifiAdapter {
    $adapters = Get-NetAdapter -Physical |
        Where-Object { $_.PhysicalMediaType -eq "Native 802.11" -and $_.Status -ne "Not Present" } |
        Sort-Object Name

    if ($adapters.Count -eq 0) {
        Write-Host "❌ No se detectó ningún adaptador WiFi en este equipo." -ForegroundColor Red
        exit 1
    }

    if ($adapters.Count -eq 1) {
        Write-Host "📶 Adaptador WiFi detectado: $($adapters[0].Name)" -ForegroundColor Green
        return @{ Elegido = $adapters[0].Name; Deshabilitados = @() }
    }

    Write-Host ""
    Write-Host "Se detectaron $($adapters.Count) adaptadores WiFi:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $adapters.Count; $i++) {
        $estado = if ($adapters[$i].Status -eq "Up") { "activo" } else { $adapters[$i].Status }
        Write-Host ("  {0}. {1}  [{2}]  — {3}" -f ($i + 1), $adapters[$i].Name, $estado, $adapters[$i].InterfaceDescription)
    }

    $idx = $null
    while ($true) {
        $entrada = Read-Host "`nElige el número del adaptador que usarás para el survey"
        if ($entrada -match '^\d+$' -and [int]$entrada -ge 1 -and [int]$entrada -le $adapters.Count) {
            $idx = [int]$entrada - 1
            break
        }
        Write-Host "  Opción no válida. Intenta de nuevo." -ForegroundColor Red
    }

    $elegido = $adapters[$idx].Name
    $otros   = $adapters | Where-Object { $_.Name -ne $elegido }

    Write-Host ""
    Write-Host "📶 Adaptador de medición: $elegido" -ForegroundColor Green

    $deshabilitados = @()
    foreach ($otro in $otros) {
        try {
            Disable-NetAdapter -Name $otro.Name -Confirm:$false -ErrorAction Stop
            Write-Host "  🔌 '$($otro.Name)' deshabilitado para evitar conflictos." -ForegroundColor DarkGray
            $deshabilitados += $otro.Name
        } catch {
            Write-Warning "No se pudo deshabilitar '$($otro.Name)': $_"
        }
    }

    return @{ Elegido = $elegido; Deshabilitados = $deshabilitados }
}

# ============================================
# FUNCIÓN: RESTAURAR ADAPTADORES DESHABILITADOS
# Siempre se llama desde el bloque finally.
# ============================================
function Restore-Adapters {
    param([string[]]$Nombres)
    if (-not $Nombres -or $Nombres.Count -eq 0) { return }
    Write-Host ""
    Write-Host "Restaurando adaptadores deshabilitados..." -ForegroundColor DarkGray
    foreach ($nombre in $Nombres) {
        try {
            Enable-NetAdapter -Name $nombre -Confirm:$false -ErrorAction Stop
            Write-Host "  🔌 '$nombre' reactivado." -ForegroundColor DarkGray
        } catch {
            Write-Warning "No se pudo reactivar '$nombre': $_"
        }
    }
}

# ============================================
# FUNCIÓN: FORZAR BANDA WiFi EN EL ADAPTADOR ELEGIDO
# Cambia la propiedad avanzada "Wireless Mode" vía Set-NetAdapterAdvancedProperty.
# Si el adaptador no soporta la propiedad, emite un aviso y continúa.
# ============================================
function Set-WifiBand {
    param(
        [string]$Adapter,
        [ValidateSet("5GHz", "Auto")]
        [string]$Banda
    )

    $valor = if ($Banda -eq "5GHz") { "IEEE 802.11a/n/ac" } else { "Auto" }

    try {
        Set-NetAdapterAdvancedProperty -Name $Adapter `
            -DisplayName "Wireless Mode" -DisplayValue $valor -ErrorAction Stop
        Write-Host "  📶 Wireless Mode ($Adapter) → $valor" -ForegroundColor DarkGray
    } catch {
        Write-Warning "No se pudo cambiar Wireless Mode en '$Adapter': $_"
        Write-Host "   El adaptador puede no soportar esta opción. Se continúa sin forzar banda." -ForegroundColor DarkGray
    }
}

# ============================================
# FUNCIÓN: OBTENER PUERTA DE ENLACE DEL ADAPTADOR
# Usa Get-NetIPConfiguration en lugar de parsear texto de ipconfig,
# por lo que no depende del idioma del sistema operativo.
# ============================================
function Get-AdapterGateway {
    param([string]$InterfaceAlias)
    try {
        $cfg = Get-NetIPConfiguration -InterfaceAlias $InterfaceAlias -ErrorAction Stop
        $gw  = $cfg.IPv4DefaultGateway.NextHop
        if ($gw -and $gw -ne "0.0.0.0") { return $gw }
    } catch {}
    return $null
}

# ============================================
# FUNCIÓN: CONECTAR A UNA RED WiFi
# Crea el perfil WPA2-PSK, inicia la conexión y espera IP vía DHCP.
# Devuelve $true si la conexión fue exitosa, $false en caso contrario.
# NO desconecta al terminar; la conexión queda activa para las mediciones.
# ============================================
function Conectar-WiFi {
    param(
        [string]$SSID,
        [string]$Password,
        [string]$Adapter,
        [int]$TimeoutSegundos = 70
    )

    Write-Host "Conectando a '$SSID' (interfaz $Adapter)..."

    netsh wlan delete profile name="$SSID" interface="$Adapter" > $null 2>&1

    $profileXml = @"
<?xml version="1.0"?>
<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
    <name>$SSID</name>
    <SSIDConfig><SSID><name>$SSID</name></SSID></SSIDConfig>
    <connectionType>ESS</connectionType>
    <connectionMode>auto</connectionMode>
    <MSM>
        <security>
            <authEncryption>
                <authentication>WPA2PSK</authentication>
                <encryption>AES</encryption>
                <useOneX>false</useOneX>
            </authEncryption>
            <sharedKey>
                <keyType>passPhrase</keyType>
                <protected>false</protected>
                <keyMaterial>$Password</keyMaterial>
            </sharedKey>
        </security>
    </MSM>
</WLANProfile>
"@
    $profilePath = "$env:TEMP\wifimap_$([System.IO.Path]::GetRandomFileName()).xml"
    $profileXml | Out-File -FilePath $profilePath -Encoding UTF8
    netsh wlan add profile filename="$profilePath" interface="$Adapter" user=all > $null 2>&1
    netsh wlan connect name="$SSID" interface="$Adapter" > $null 2>&1
    Remove-Item $profilePath -ErrorAction SilentlyContinue

    # Esperar asociación
    $startTime = Get-Date
    $ifaceStr  = ""
    while ((Get-Date) -lt $startTime.AddSeconds($TimeoutSegundos)) {
        $ifaceStr = netsh wlan show interfaces | Out-String
        if ($ifaceStr -match "SSID\s*:\s*$([regex]::Escape($SSID))\s*(\r?\n|$)") {
            Write-Host "  ✅ Asociación WiFi lograda. Esperando IP..."
            break
        }
        $elapsed = [math]::Round(((Get-Date) - $startTime).TotalSeconds)
        if ($elapsed % 10 -eq 0 -and $elapsed -gt 0) {
            Write-Host "    Esperando asociación a '$SSID'... ($elapsed s)"
        }
        Start-Sleep -Seconds 2
    }

    if (-not ($ifaceStr -match "SSID\s*:\s*$([regex]::Escape($SSID))")) {
        Write-Host "  ❌ No se pudo asociar a '$SSID' (timeout o clave incorrecta)." -ForegroundColor Red
        netsh wlan disconnect interface="$Adapter" > $null 2>&1
        return $false
    }

    # Esperar IP vía DHCP
    $connected = $false
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        Write-Host "    Obteniendo IP (intento $attempt/4)..."
        netsh interface ip set address name="$Adapter" source=dhcp > $null 2>&1
        Start-Sleep -Seconds 5
        $gw = Get-AdapterGateway -InterfaceAlias $Adapter
        if ($gw) {
            Write-Host "  ✅ Puerta de enlace: $gw"
            $connected = $true
            break
        }
        Write-Host "    Sin puerta de enlace válida. Reintentando..."
        Start-Sleep -Seconds 3
    }

    if (-not $connected) {
        Write-Host "  ❌ No se obtuvo IP por DHCP." -ForegroundColor Red
        netsh wlan disconnect interface="$Adapter" > $null 2>&1
        return $false
    }

    return $true
}

# ============================================
# FUNCIÓN: ESCANEAR REDES Y PEDIR AL TÉCNICO QUE ELIJA UNA
# ============================================
function Select-Ssid {
    Write-Host ""
    Write-Host "🔍 Escaneando redes WiFi visibles..." -ForegroundColor Cyan

    $tempCsv = "$env:TEMP\wifimap_listado.csv"
    Remove-Item $tempCsv -ErrorAction SilentlyContinue

    try {
        Start-Process -NoNewWindow -Wait `
            -FilePath $wifiInfoViewExe `
            -ArgumentList "/NumberOfScans 3 /scomma `"$tempCsv`""
        Start-Sleep -Milliseconds 500
    } catch {
        Write-Host "❌ Error ejecutando WifiInfoView: $_" -ForegroundColor Red
        exit 1
    }

    if (-not (Test-Path $tempCsv)) {
        Write-Host "❌ WifiInfoView no generó el listado de redes." -ForegroundColor Red
        exit 1
    }

    $lines = (Get-Content $tempCsv -Encoding UTF8 -Raw) -split "`r?`n" | Where-Object { $_ -match '\S' }
    Remove-Item $tempCsv -ErrorAction SilentlyContinue

    if ($lines.Count -lt 2) {
        Write-Host "❌ No se detectaron redes WiFi en el entorno." -ForegroundColor Red
        exit 1
    }

    $headers   = $lines[0] -split ","
    $ssidIndex = [array]::IndexOf(($headers | ForEach-Object { $_.Trim('"') }), "SSID")

    $ssidsVistas = [System.Collections.Generic.List[string]]::new()
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $cols = $lines[$i] -split ","
        if ($ssidIndex -ge 0 -and $ssidIndex -lt $cols.Count) {
            $nombre = $cols[$ssidIndex].Trim().Trim('"')
            if ($nombre -and -not $ssidsVistas.Contains($nombre)) {
                $ssidsVistas.Add($nombre)
            }
        }
    }

    if ($ssidsVistas.Count -eq 0) {
        Write-Host "❌ No se detectaron SSIDs válidos." -ForegroundColor Red
        exit 1
    }

    Write-Host ""
    Write-Host "Redes WiFi detectadas:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $ssidsVistas.Count; $i++) {
        Write-Host ("  {0}. {1}" -f ($i + 1), $ssidsVistas[$i])
    }

    while ($true) {
        $entrada = Read-Host "`nElige el número de la red a medir"
        if ($entrada -match '^\d+$' -and [int]$entrada -ge 1 -and [int]$entrada -le $ssidsVistas.Count) {
            return $ssidsVistas[[int]$entrada - 1]
        }
        Write-Host "  Opción no válida. Intenta de nuevo." -ForegroundColor Red
    }
}

# ============================================
# FUNCIÓN: OBTENER INFO WiFi (WifiInfoView + netsh)
# ============================================
function Get-WiFiInfo {
    $wifiData = @{
        SSID          = ""; BSSID         = ""; PHYType       = ""; Channel       = ""
        ChannelWidth  = ""; Frequency     = ""; RSSI          = ""; SignalQuality = ""
        MaxSpeed      = ""; TxRate        = ""; RxRate        = ""; Security      = ""
    }

    $tempCsv = "$env:TEMP\wifimap_scan.csv"
    try {
        Remove-Item $tempCsv -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 100
        Start-Process -NoNewWindow -Wait `
            -FilePath $wifiInfoViewExe `
            -ArgumentList "/NumberOfScans 3 /scomma `"$tempCsv`""
        Start-Sleep -Milliseconds 500
    } catch {
        Write-Warning "Error ejecutando WifiInfoView: $_"
        return $wifiData
    }

    if (-not (Test-Path $tempCsv)) {
        Write-Warning "WifiInfoView no generó archivo de salida."
        return $wifiData
    }

    try {
        $lines = (Get-Content $tempCsv -Encoding UTF8 -Raw) -split "`r?`n" | Where-Object { $_ -match '\S' }
        if ($lines.Count -ge 2) {
            $headers = $lines[0] -split ","

            for ($i = 1; $i -lt $lines.Count; $i++) {
                $line = $lines[$i].Trim()
                if ([string]::IsNullOrWhiteSpace($line)) { continue }

                # Parser CSV robusto que respeta campos entre comillas
                $cols = @(); $inQuote = $false; $current = ""
                foreach ($char in $line.ToCharArray()) {
                    if ($char -eq '"') { $inQuote = -not $inQuote }
                    elseif ($char -eq ',' -and -not $inQuote) { $cols += $current; $current = "" }
                    else { $current += $char }
                }
                $cols += $current

                $row = @{}
                for ($h = 0; $h -lt $headers.Count -and $h -lt $cols.Count; $h++) {
                    $row[$headers[$h].Trim().Trim('"')] = $cols[$h].Trim().Trim('"')
                }

                if ($row["Connected"] -eq "Yes") {
                    $wifiData.SSID          = $row["SSID"]           ?? ""
                    $wifiData.BSSID         = $row["MAC Address"]    ?? ""
                    $wifiData.PHYType       = $row["PHY Type"]       ?? ""
                    $wifiData.Channel       = $row["Channel"]        ?? ""
                    $wifiData.ChannelWidth  = $row["Channel Width"]  ?? ""
                    $wifiData.Frequency     = $row["Frequency"]      ?? ""
                    $wifiData.RSSI          = $row["RSSI"]           ?? ""
                    $wifiData.SignalQuality = $row["Signal Quality"] ?? ""
                    $wifiData.MaxSpeed      = $row["Maximum Speed"]  ?? ""
                    $wifiData.Security      = $row["Security"]       ?? ""
                    break
                }
            }
        }
    } catch {
        Write-Warning "Error parseando CSV de WifiInfoView: $_"
    }
    Remove-Item $tempCsv -ErrorAction SilentlyContinue

    # TxRate y RxRate desde netsh (cmd evita problemas de encoding con tildes)
    try {
        $netshOut = & cmd /c "netsh wlan show interfaces" 2>$null | Out-String
        $txRaw = if ($netshOut -match "transmis[^\d]+(\d+)") { $matches[1] } else { "" }
        $rxRaw = if ($netshOut -match "recep[^\d]+(\d+)")    { $matches[1] } else { "" }
        $wifiData.TxRate = if ($txRaw) { "$txRaw Mbps" } else { "" }
        $wifiData.RxRate = if ($rxRaw) { "$rxRaw Mbps" } else { "" }
    } catch {
        Write-Warning "Error obteniendo TxRate/RxRate desde netsh: $_"
    }

    return $wifiData
}

# ============================================
# FUNCIÓN: ESCAPAR CAMPO CSV
# ============================================
function Escape-CsvField {
    param([string]$value)
    if ($value -match '[";`n`r]') {
        return "`"$($value -replace '"', '""')`""
    }
    return $value
}

# ============================================
# FUNCIÓN: GUARDAR RESULTADO EN CSV Y JSON
# El JSON es la fuente de verdad completa; el CSV es para análisis tabular.
# ============================================
function Save-Result {
    param(
        [string]$Ubicacion,
        [string]$Posicion,
        [hashtable]$WifiInfo,
        [bool]$ConexionExitosa,
        [string]$Parametros
    )

    $fecha = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    # CSV
    $campos = @(
        $fecha, $Ubicacion, $Posicion,
        $WifiInfo.SSID, $WifiInfo.BSSID, $WifiInfo.PHYType, $WifiInfo.Channel,
        $WifiInfo.ChannelWidth, $WifiInfo.Frequency, $WifiInfo.RSSI,
        $WifiInfo.SignalQuality, $WifiInfo.MaxSpeed, $WifiInfo.TxRate,
        $WifiInfo.RxRate, $WifiInfo.Security, $ConexionExitosa,
        (Escape-CsvField $Parametros)
    )
    Add-Content -Path $csvLog -Value ($campos -join ";") -Encoding UTF8

    # JSON
    $jsonContent = Get-Content $jsonLog -Raw -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($jsonContent)) {
        $jsonArray = @()
    } else {
        try {
            $jsonArray = $jsonContent | ConvertFrom-Json
            if ($null -eq $jsonArray)             { $jsonArray = @() }
            if ($jsonArray -isnot [System.Array]) { $jsonArray = @($jsonArray) }
        } catch { $jsonArray = @() }
    }

    $jsonArray = $jsonArray + @([ordered]@{
        FechaHora       = $fecha
        Ubicacion       = $Ubicacion
        Posicion        = $Posicion
        ConexionExitosa = $ConexionExitosa
        Parametros      = $Parametros
        WifiInfo        = $WifiInfo
    })
    $jsonArray | ConvertTo-Json -Depth 10 | Set-Content $jsonLog -Encoding UTF8
}

# ============================================
# FUNCIÓN: MEDIR COBERTURA EN LAS 5 POSICIONES FIJAS
# ============================================
function Measure-Cobertura {
    param([string]$Ubicacion, [int]$PausaSegundos = 1)

    $instrucciones = @{
        "EsquinaDerechaEntrada"   = "📍 Posición 1/5 — ESQUINA DERECHA al entrar"
        "EsquinaIzquierdaEntrada" = "📍 Posición 2/5 — ESQUINA IZQUIERDA al entrar"
        "EsquinaIzquierdaFondo"   = "📍 Posición 3/5 — ESQUINA IZQUIERDA al fondo"
        "EsquinaDerechaFondo"     = "📍 Posición 4/5 — ESQUINA DERECHA al fondo"
        "CentroAula"              = "📍 Posición 5/5 — CENTRO del aula"
    }

    foreach ($posicion in $posicionesCobertura) {
        Write-Host ""
        Write-Host $instrucciones[$posicion] -ForegroundColor Cyan
        Write-Host "   Colócate en esa posición y pulsa ENTER para medir."
        Read-Host | Out-Null
        Start-Sleep -Seconds $PausaSegundos

        Write-Host "   Midiendo señal..." -NoNewline
        $wifiInfo = Get-WiFiInfo
        Write-Host " ✓ SSID=$($wifiInfo.SSID) | BSSID=$($wifiInfo.BSSID) | RSSI=$($wifiInfo.RSSI) dBm | Señal=$($wifiInfo.SignalQuality)% | Canal=$($wifiInfo.Channel)"

        Save-Result `
            -Ubicacion $Ubicacion -Posicion $posicion `
            -WifiInfo $wifiInfo -ConexionExitosa $true `
            -Parametros "posicion=$posicion"
    }
}

# ============================================
# PROGRAMA PRINCIPAL
# ============================================
Write-Host ""
Write-Host "╔══════════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║   MEDICIÓN DE COBERTURA WiFi — CENTROS EDUCATIVOS ║" -ForegroundColor Cyan
Write-Host "╚══════════════════════════════════════════════════╝" -ForegroundColor Cyan
Write-Host ""

# Variables de log (se asignan en la fase de configuración)
$csvLog  = ""
$jsonLog = ""

# --- PASO 1: SELECCIONAR ADAPTADOR Y FORZAR BANDA 5 GHz ---
$adapterInfo    = Select-WifiAdapter
$wifiAdapter    = $adapterInfo.Elegido
$deshabilitados = $adapterInfo.Deshabilitados

try {

    Set-WifiBand -Adapter $wifiAdapter -Banda "5GHz"

    # --- PASO 2: CONFIGURACIÓN O REANUDACIÓN DE SESIÓN ---

    $centro      = ""
    $ssidElegido = ""
    $claveEleg   = ""
    $reanudar    = $false

    if (Test-Path $configPath) {
        try {
            $cfg = Get-Content $configPath -Raw | ConvertFrom-Json
            Write-Host ""
            Write-Host "Se encontró una sesión anterior:" -ForegroundColor Yellow
            Write-Host "   Centro : $($cfg.Centro)"
            Write-Host "   Red    : $($cfg.SSID)"
            Write-Host "   Inicio : $($cfg.TimestampInicio)"
            Write-Host ""
            $resp = Read-Host "¿Continuar con esta sesión? (S/N)"
            if ($resp.Trim().ToUpper() -eq "S") {
                $centro      = $cfg.Centro
                $ssidElegido = $cfg.SSID
                $claveEleg   = $cfg.WifiPass
                $csvLog  = "$scriptDir\$($centro)_$($cfg.TimestampInicio).csv"
                $jsonLog = "$scriptDir\$($centro)_$($cfg.TimestampInicio).json"

                if (-not (Test-Path $csvLog) -or -not (Test-Path $jsonLog)) {
                    Write-Host "❌ No se encontraron los archivos de log esperados:" -ForegroundColor Red
                    Write-Host "   $csvLog"
                    Write-Host "   $jsonLog"
                    Write-Host "   Elimine config.json para iniciar una nueva sesión."
                    exit 1
                }

                Write-Host "📂 Reanudando sesión de '$centro' — red '$ssidElegido'" -ForegroundColor Green
                $reanudar = $true
            }
        } catch {
            Write-Warning "No se pudo leer config.json: $_. Se iniciará una sesión nueva."
        }
    }

    if (-not $reanudar) {
        # --- Sesión nueva ---
        Write-Host ""
        Write-Host "=== NUEVA SESIÓN ===" -ForegroundColor Yellow
        Write-Host ""

        $centro = Read-Host "Nombre del centro educativo"

        $ssidElegido = Select-Ssid

        $claveEleg = Read-Host "Clave WiFi para '$ssidElegido'"

        # Probar conexión antes de guardar nada
        Write-Host ""
        Write-Host "Probando conexión a '$ssidElegido'..."
        $conectado = Conectar-WiFi -SSID $ssidElegido -Password $claveEleg `
                                   -Adapter $wifiAdapter -TimeoutSegundos $wifiConnectTimeout

        if (-not $conectado) {
            Write-Host ""
            Write-Host "❌ No se pudo conectar. Comprueba el SSID y la clave e inténtalo de nuevo." -ForegroundColor Red
            exit 1
        }

        # Guardar configuración y crear logs
        $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
        @{
            Centro          = $centro
            SSID            = $ssidElegido
            WifiPass        = $claveEleg
            TimestampInicio = $timestamp
        } | ConvertTo-Json | Set-Content -Path $configPath -Encoding UTF8

        $csvLog  = "$scriptDir\$($centro)_$($timestamp).csv"
        $jsonLog = "$scriptDir\$($centro)_$($timestamp).json"

        "FechaHora;Ubicacion;Posicion;SSID;BSSID;PHYType;Channel;ChannelWidth_MHz;Frequency_GHz;RSSI_dBm;SignalQuality_pct;MaxSpeed_Mbps;TxRate;RxRate;Security;ConexionExitosa;Parametros" |
            Out-File -FilePath $csvLog -Encoding UTF8
        "[]" | Out-File -FilePath $jsonLog -Encoding UTF8

        Write-Host ""
        Write-Host "✅ Configuración guardada. Logs creados:" -ForegroundColor Green
        Write-Host "   CSV:  $csvLog"
        Write-Host "   JSON: $jsonLog"

        Write-Host "  Estabilizando conexión ($postConnectWait s)..."
        Start-Sleep -Seconds $postConnectWait

    } else {
        # Reanudación: hay que volver a conectar
        $conectado = $false
        while (-not $conectado) {
            $conectado = Conectar-WiFi -SSID $ssidElegido -Password $claveEleg `
                                       -Adapter $wifiAdapter -TimeoutSegundos $wifiConnectTimeout
            if (-not $conectado) {
                Write-Host ""
                Write-Host "  ❌ No se pudo conectar a '$ssidElegido'." -ForegroundColor Red
                $reintento = Read-Host "  Introduce la clave correcta, o escribe FIN para abortar"
                if ($reintento.Trim().ToLower() -eq "fin") {
                    Write-Host "Conexión abortada." -ForegroundColor Red
                    exit 1
                }
                $claveEleg = $reintento
                # Actualizar clave en config.json si cambió
                try {
                    $cfg = Get-Content $configPath -Raw | ConvertFrom-Json
                    $cfg.WifiPass = $claveEleg
                    $cfg | ConvertTo-Json | Set-Content -Path $configPath -Encoding UTF8
                } catch {}
            }
        }

        Write-Host "  Estabilizando conexión ($postConnectWait s)..."
        Start-Sleep -Seconds $postConnectWait
    }

    # --- PASO 3: BUCLE DE MEDICIÓN ---
    Write-Host ""
    Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Yellow
    Write-Host "📡 Midiendo red: $ssidElegido  |  Centro: $centro" -ForegroundColor Yellow
    Write-Host "   Adaptador: $wifiAdapter  |  Banda: 5 GHz forzada" -ForegroundColor Yellow
    Write-Host "   Escribe 'FIN' para terminar." -ForegroundColor Yellow
    Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Yellow

    while ($true) {
        Write-Host ""
        $ubicacion = Read-Host "📌 Ubicación (aula, pasillo...) o 'FIN' para terminar"
        if ($ubicacion.Trim().ToLower() -eq "fin") { break }
        Measure-Cobertura -Ubicacion $ubicacion -PausaSegundos $pausaEntrePosiciones
        Write-Host "  ✅ '$ubicacion' completada." -ForegroundColor Green
    }

    Write-Host ""
    Write-Host "Desconectando de '$ssidElegido'..."
    netsh wlan disconnect interface="$wifiAdapter" > $null 2>&1

} finally {
    # Restaurar siempre banda y adaptadores, incluso si el script falla
    Set-WifiBand -Adapter $wifiAdapter -Banda "Auto"
    Restore-Adapters -Nombres $deshabilitados
}

Write-Host ""
Write-Host "🏁 Mediciones completadas. Logs guardados:" -ForegroundColor Cyan
Write-Host "   CSV:  $csvLog"
Write-Host "   JSON: $jsonLog"
