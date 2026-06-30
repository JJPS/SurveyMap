# SurveyMap — Medición de cobertura WiFi en centros educativos

Suite de scripts PowerShell para medir y registrar la cobertura WiFi en
centros educativos de la Dirección Provincial de Educación de Melilla.

---

## Requisitos

- Windows con PowerShell 5.1 o superior
- Ejecutar siempre **como Administrador**
- [WifiInfoView](https://www.nirsoft.net/utils/wifi_information_view.html) (Nirsoft)
  colocado en `<carpeta del script>\WiFiInfoView\WifiInfoView.exe`

---

## Instalación

1. Descargar o clonar el repositorio.
2. Descargar WifiInfoView y colocar `WifiInfoView.exe` en la subcarpeta `WiFiInfoView\`.
3. En PowerShell **como Administrador**, desde la carpeta del script, desbloquear el fichero:

```powershell
Unblock-File .\wifimap.ps1
```

Si el error de política de ejecución persiste:

```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

---

## Uso

```powershell
.\wifimap.ps1
```

El script guía al técnico paso a paso:

### 1. Selección de adaptador WiFi

- Si el equipo tiene un solo adaptador, se usa automáticamente.
- Si hay varios, el script los lista y el técnico elige por número.
  Los demás adaptadores se deshabilitan temporalmente para evitar
  conflictos y se restauran al terminar.
- El adaptador elegido se fuerza a **banda 5 GHz** durante toda la
  sesión y se restaura a configuración automática al finalizar.

### 2. Configuración de sesión

- Si existe una sesión anterior (`config.json`), el script pregunta
  si continuar con ella o iniciar una nueva.
- En sesión nueva, pide:
  - Nombre del centro educativo
  - Red WiFi a medir (muestra la lista de redes detectadas; el técnico
    elige por número)
  - Clave WiFi de la red elegida
- Valida la conexión antes de crear los ficheros de log. Si la clave
  es incorrecta o no hay cobertura, avisa y termina sin guardar nada.

### 3. Medición por ubicaciones

El script entra en un bucle. En cada iteración:

1. Pide el nombre del aula o espacio (o `FIN` para terminar).
2. Guía al técnico por **5 posiciones fijas** dentro del aula:

| Posición | Descripción |
|----------|-------------|
| 1 | Esquina derecha al entrar |
| 2 | Esquina izquierda al entrar |
| 3 | Esquina izquierda al fondo |
| 4 | Esquina derecha al fondo |
| 5 | Centro del aula |

En cada posición el técnico se coloca y pulsa **ENTER**. El script
captura automáticamente SSID, BSSID, canal, RSSI, calidad de señal,
ancho de canal, frecuencia, TxRate, RxRate y protocolo de seguridad.

> **Una red por sesión.** Para medir Profesores y Alumnos hay que
> ejecutar el script dos veces, una por cada red.

---

## Ficheros generados

Cada sesión genera dos ficheros en la misma carpeta del script:

| Fichero | Contenido |
|---------|-----------|
| `{centro}_{timestamp}.csv` | Datos tabulares para análisis rápido |
| `{centro}_{timestamp}.json` | Fuente de verdad completa con todos los campos |

El fichero `config.json` guarda el estado de la sesión activa para
permitir reanudarla si el script se interrumpe.

---

## Datos capturados por posición

| Campo | Descripción |
|-------|-------------|
| `FechaHora` | Fecha y hora exacta de la medición |
| `Ubicacion` | Nombre del aula introducido por el técnico |
| `Posicion` | Punto dentro del aula (p. ej. `EsquinaDerechaEntrada`) |
| `SSID` | Nombre de la red WiFi medida |
| `BSSID` | MAC del punto de acceso que sirve la conexión |
| `PHYType` | Estándar WiFi negociado (802.11ax, 802.11ac, etc.) |
| `Channel` | Canal WiFi (1-13 → 2,4 GHz · 36-177 → 5 GHz) |
| `ChannelWidth_MHz` | Ancho de canal en MHz (20, 40, 80, 160) |
| `Frequency_GHz` | Frecuencia central del canal |
| `RSSI_dBm` | Potencia de señal recibida en dBm |
| `SignalQuality_pct` | Calidad de señal en % (transformación del RSSI) |
| `MaxSpeed_Mbps` | Velocidad máxima teórica del AP |
| `TxRate` | Velocidad de transmisión negociada (subida) |
| `RxRate` | Velocidad de recepción negociada (bajada) |
| `Security` | Protocolo de seguridad (WPA2-PSK, WPA3-PSK, etc.) |
| `ConexionExitosa` | Si el equipo estaba asociado al AP (True/False) |

**Referencia RSSI:**

| RSSI | Calidad |
|------|---------|
| −50 dBm o mejor | Excelente |
| −60 dBm | Muy buena |
| −70 dBm | Aceptable |
| −80 dBm | Débil |
| −90 dBm o peor | Muy débil / nula |

---

## Estructura de ficheros

```
carpeta_script\
├── wifimap.ps1
├── config.json              ← generado por el script (sesión activa)
├── {centro}_{timestamp}.csv ← resultados (generado por el script)
├── {centro}_{timestamp}.json
└── WiFiInfoView\
      └── WifiInfoView.exe
```

---

## Adaptación a un nuevo equipo

El script detecta los adaptadores automáticamente, por lo que no
requiere edición de código al cambiar de equipo.

El único ajuste manual posible es el **forzado de banda 5 GHz**, ya que
el nombre de la propiedad avanzada varía según el fabricante:

| Fabricante | Propiedad | Valor 5 GHz |
|------------|-----------|-------------|
| Realtek / USB genérico | `Wireless Mode` | `IEEE 802.11a/n/ac` |
| Intel | `Preferred Band` | `3. Prefer 5GHz band` |
| Qualcomm/Atheros | `Preferred Band` | `5GHz` |

Si el adaptador usa valores distintos, editar la función `Set-WifiBand`
en `wifimap.ps1`. Ver `ADAPTACION_EQUIPO.txt` para instrucciones
detalladas.

Para verificar las propiedades del adaptador:

```powershell
Get-NetAdapterAdvancedProperty -Name "Wi-Fi" |
  Select-Object DisplayName, DisplayValue |
  Format-Table -AutoSize
```

Si el adaptador no soporta la propiedad, el script muestra una
advertencia y continúa sin forzar banda.

---

## Envío de resultados

Enviar los ficheros `.csv` y `.json` generados a la incidencia relacionada en el GLPI

---

## Licencia

__<center>GNU GENERAL PUBLIC LICENSE</center>__

<center>Version 3, 29 June 2007</center>

<center>Copyright (C) 2007 Free Software Foundation, Inc. <https://fsf.org/>
Everyone is permitted to copy and distribute verbatim copies
of this license document, but changing it is not allowed.</center>
