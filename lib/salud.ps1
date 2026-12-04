# Datos de salud del equipo para el resumen final (todo de solo lectura: aqui no se cambia nada).
# Get-SaludEquipo junta todo y deja el detalle en el log (paso 17); lib\resumen.ps1 lo muestra.
# Se carga con dot-sourcing desde limpiar.ps1 (usa su funcion Log).

# Lee el estado de WinRE de la salida de "reagentc /info". Solo mira la linea del estado
# ("Windows RE status: Enabled" / "Estado de Windows RE: Enabled"), no el resto del texto.
# Devuelve $true, $false o $null si no se reconoce.
function Get-EstadoWinRE($texto) {
    foreach ($linea in "$texto" -split "`n") {
        if ($linea -match '(status|estado)[^:]*:\s*(\S+)') {
            if ($Matches[2] -match '^(Enabled|Habilitado)$') { return $true }
            if ($Matches[2] -match '^(Disabled|Deshabilitado)$') { return $false }
        }
    }
    return $null
}

# Eventos del registro System (u otro, con $registro) de los ultimos $dias dias. Devuelve $null si no se pudo
# leer el registro. Sin try/catch: un error atrapado igual queda escrito en el log.
function Get-EventosSistema($filtro, $dias, $registro = 'System') {
    $filtro = $filtro.Clone()
    $filtro.LogName = $registro
    $filtro.StartTime = (Get-Date).AddDays(-$dias)
    $eventos = @(Get-WinEvent -FilterHashtable $filtro -ErrorAction SilentlyContinue -ErrorVariable errEventos)
    # "No hay eventos" tambien llega como error (en cualquier idioma); se reconoce por su Id
    if ($errEventos -and $errEventos[0].FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { return $null }
    # La coma evita que una lista vacia se convierta en $null al devolverla
    return , $eventos
}

# Instantaneas de $unidad que Windows borro solo desde $desde (evento 33 de volsnap): al crear un punto nuevo,
# si los puntos pasan de su limite de espacio, borra la instantanea mas vieja. Caso real del 28/11/2026: al
# crear el punto del paso 10 borro una, y los puntos bajaron de 8,95 a 6,44 GB sin que el paso 15 borrara
# nada. Devuelve la cantidad, o $null si no se pudo leer el registro.
function Get-InstantaneasPorLimite($desde, $unidad = 'C:') {
    $dias = [math]::Max([double]0.001, ((Get-Date) - $desde).TotalDays)
    $eventos = Get-EventosSistema @{ ProviderName = 'volsnap'; Id = 33 } $dias
    if ($null -eq $eventos) { return $null }
    return Select-InstantaneasPorLimite $eventos $unidad
}

# La unidad va en la segunda propiedad del evento ("C:"); la primera es el dispositivo de la instantanea
function Select-InstantaneasPorLimite($eventos, $unidad) {
    return @($eventos | Where-Object {
        $_.Id -eq 33 -and @($_.Properties).Count -ge 2 -and "$($_.Properties[1].Value)" -eq $unidad
    }).Count
}

# Pantallazos azules y apagados sin cerrar bien de los ultimos $dias dias:
#   1001 de WER-SystemErrorReporting = pantallazo azul (BugCheck)
#   41 de Kernel-Power = Windows se reinicio sin cerrar bien (tras un pantallazo, un corte de luz,
#   manteniendo el boton de encendido...). El 6008 no se cuenta: acompana al 41 y se contaria doble.
# Lo usa tambien el paso 7 para no borrar los volcados de memoria de un pantallazo reciente.
function Get-CuelguesRecientes($dias = 30) {
    $eventos = Get-EventosSistema @{ Id = 41, 1001 } $dias
    if ($null -eq $eventos) { return $null }
    $pantallazos = @($eventos | Where-Object { $_.Id -eq 1001 -and $_.ProviderName -eq 'Microsoft-Windows-WER-SystemErrorReporting' })
    $apagados = @($eventos | Where-Object { $_.Id -eq 41 -and $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' })
    [pscustomobject]@{
        Pantallazos      = $pantallazos.Count
        # Un pantallazo azul tambien deja un 41: se restan para no contarlo dos veces
        OtrosApagados    = [math]::Max(0, $apagados.Count - $pantallazos.Count)
        Ultimo           = (@($pantallazos) + @($apagados) | Sort-Object TimeCreated | Select-Object -Last 1).TimeCreated
        UltimoPantallazo = ($pantallazos | Sort-Object TimeCreated | Select-Object -Last 1).TimeCreated
    }
}

# --- Arranque de Windows (registro Diagnostics-Performance, solo administrador) ---
# 100 = un arranque (BootTime en ms: desde el encendido hasta el escritorio listo y en calma).
# 101/102/103 = un programa, driver o servicio que tardo mas de lo normal (DegradationTime en ms).
# Windows guarda cada arranque (en este equipo, un ano de historia en 1 MB), asi que la tendencia sale de
# ahi y no de historial.csv, que solo veria un arranque por limpieza.

# Datos de un evento (los <Data Name=...> de su XML) como hashtable
function ConvertFrom-EventoXml($xml) {
    $datos = @{}
    foreach ($d in ([xml]$xml).Event.EventData.Data) { $datos["$($d.Name)"] = "$($d.'#text')" }
    return $datos
}

# Eventos de arranque de los ultimos $dias dias, ya leidos: Id, Fecha y Datos. $null si no se pudo leer.
function Get-EventosArranque($dias = 120) {
    $eventos = Get-EventosSistema @{ Id = 100, 101, 102, 103 } $dias 'Microsoft-Windows-Diagnostics-Performance/Operational'
    if ($null -eq $eventos) { return $null }
    return , @($eventos | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Fecha = $_.TimeCreated; Datos = ConvertFrom-EventoXml $_.ToXml() } })
}

function Get-Mediana($valores) {
    $v = @($valores | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    $m = [math]::Floor($v.Count / 2)
    if ($v.Count % 2) { return [double]$v[$m] }
    return ([double]$v[$m - 1] + [double]$v[$m]) / 2
}

# Tiempo de arranque: mediana de los ultimos 30 dias frente a la de 30 a 120 dias atras (mediana y no
# promedio: un arranque con actualizaciones dura minutos y no dice nada del resto). Nivel AVISO solo si
# empeoro 50 % y al menos 15 s, con 3 arranques o mas en cada periodo; asi no salta por arranques sueltos.
function Get-ResumenArranque($eventos, $ahora = (Get-Date)) {
    $arranques = @($eventos | Where-Object { $_.Id -eq 100 -and [double]$_.Datos.BootTime -gt 0 } |
        ForEach-Object { [pscustomobject]@{ Fecha = $_.Fecha; Segundos = [double]$_.Datos.BootTime / 1000 } })
    if ($arranques.Count -eq 0) { return $null }
    $recientes = @($arranques | Where-Object { $_.Fecha -gt $ahora.AddDays(-30) })
    $anteriores = @($arranques | Where-Object { $_.Fecha -le $ahora.AddDays(-30) })
    $mediana = if ($recientes.Count -ge 3) { Get-Mediana $recientes.Segundos } else { $null }
    $medianaAntes = if ($anteriores.Count -ge 3) { Get-Mediana $anteriores.Segundos } else { $null }
    [pscustomobject]@{
        Ultimo       = ($arranques | Sort-Object Fecha | Select-Object -Last 1).Segundos
        Mediana      = $mediana
        Cantidad     = $recientes.Count
        MedianaAntes = $medianaAntes
        MasLento     = [bool]($mediana -and $medianaAntes -and $mediana -ge 1.5 * $medianaAntes -and $mediana - $medianaAntes -ge 15)
    }
}

# Lo que mas retraso el arranque en los ultimos $dias dias (eventos 101-103), sumado por programa, del que
# mas al que menos. No cuenta lo que es parte de Windows (en la carpeta de Windows o de Defender, y los
# drivers de Microsoft): no se puede quitar, y llenaria la lista de dwm.exe y svchost.exe.
function Select-RetrasosArranque($eventos, $dias = 30, $ahora = (Get-Date)) {
    $sistema = @($env:SystemRoot, "$env:ProgramData\Microsoft\Windows Defender") | Where-Object { $_ } | ForEach-Object { "$_\" }
    $propios = @($eventos | Where-Object { $_.Id -in 101, 102, 103 -and $_.Fecha -gt $ahora.AddDays(-$dias) } | Where-Object {
        $ruta = "$($_.Datos.Path)"
        if ($_.Id -eq 102) { "$($_.Datos.CompanyName)" -notmatch '^Microsoft' }
        else { -not ($sistema | Where-Object { $ruta.StartsWith($_, 'OrdinalIgnoreCase') }) }
    })
    return , @($propios | Group-Object { "$($_.Datos.Name)" } | ForEach-Object {
        $e = $_.Group[0]
        $tipo = switch ($e.Id) { 101 { 'programa' } 102 { 'driver' } default { 'servicio' } }
        [pscustomobject]@{
            Nombre   = if ($e.Datos.FriendlyName) { $e.Datos.FriendlyName } else { $e.Datos.Name }
            Tipo     = $tipo
            Veces    = $_.Count
            Segundos = ($_.Group | ForEach-Object { [double]$_.Datos.DegradationTime } | Measure-Object -Sum).Sum / 1000
        }
    } | Sort-Object Segundos -Descending)
}

# Plan de energia activo, de la salida de "powercfg /getactivescheme" (en cualquier idioma: se busca el GUID y
# el nombre entre parentesis). AhorroEnergia: es el plan "Ahorro de energia" de Windows, que limita el
# procesador. Un plan personalizado se muestra con su nombre. $null si no se reconoce.
function ConvertFrom-PlanEnergia($texto) {
    if ("$texto" -notmatch '([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s*\(([^)]*)\)') { return $null }
    [pscustomobject]@{
        Guid          = $Matches[1].ToLower()
        Nombre        = $Matches[2].Trim()
        AhorroEnergia = $Matches[1] -eq 'a1841308-3541-4fab-bc81-f71556f20b4a'
    }
}

# Apps que se cerraron solas (Application Error, 1000) o se colgaron (Application Hang, 1002) al menos
# $minimo veces, de la que mas a la que menos. $fallos: objetos con App (nombre del .exe).
function Select-AppsQueFallan($fallos, $minimo = 3) {
    return , @($fallos | Group-Object App | Where-Object { $_.Count -ge $minimo } | Sort-Object Count -Descending |
        ForEach-Object { [pscustomobject]@{ App = $_.Name; Veces = $_.Count } })
}

# Lee los fallos de apps de los ultimos $dias dias. $null si no se pudo leer el registro Application.
function Get-AppsQueFallan($dias = 7) {
    $eventos = Get-EventosSistema @{ ProviderName = 'Application Error', 'Application Hang'; Id = 1000, 1002 } $dias 'Application'
    if ($null -eq $eventos) { return $null }
    # El primer dato del evento es el nombre del .exe
    return , (Select-AppsQueFallan @($eventos | ForEach-Object { [pscustomobject]@{ App = "$($_.Properties[0].Value)" } }))
}

# Resultado de la ultima prueba del Diagnostico de memoria de Windows (mdsched), de sus eventos en System:
# 1101/1201 = sin errores; 1102/1202 = encontro errores de hardware. $null si nunca se hizo.
function Select-UltimaPruebaMemoria($eventos) {
    $ultima = $eventos | Where-Object { $_.Id -in 1101, 1102, 1201, 1202 } | Sort-Object Fecha | Select-Object -Last 1
    if (-not $ultima) { return $null }
    [pscustomobject]@{ Fecha = $ultima.Fecha; ConErrores = $ultima.Id -in 1102, 1202 }
}

function Get-UltimaPruebaMemoria {
    $eventos = Get-EventosSistema @{ ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } 3650
    Select-UltimaPruebaMemoria @($eventos | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Fecha = $_.TimeCreated } })
}

# Errores de hardware que Windows registra (WHEA): memoria RAM, CPU, PCIe, discos.
#   Nivel 2 (error) = no se pudo corregir: grave.
#   Nivel 3 (advertencia) = el hardware lo corrigio: unos pocos son normales; muchos anuncian una falla.
function Get-ErroresHardware($dias = 30) {
    $eventos = Get-EventosSistema @{ ProviderName = 'Microsoft-Windows-WHEA-Logger' } $dias
    if ($null -eq $eventos) { return $null }
    [pscustomobject]@{
        Graves     = @($eventos | Where-Object { $_.Level -in 1, 2 }).Count
        Corregidos = @($eventos | Where-Object { $_.Level -eq 3 }).Count
        Ultimo     = ($eventos | Sort-Object TimeCreated | Select-Object -Last 1).TimeCreated
    }
}

# Estado del antivirus de Windows (Defender). $null si no se pudo leer (por ejemplo, desinstalado por otro antivirus).
function Get-EstadoDefender {
    $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue -ErrorVariable errMp
    if ($errMp -or -not $mp) { return $null }
    [pscustomobject]@{
        Modo        = "$($mp.AMRunningMode)"   # 'Normal'; 'Passive' u otro si hay otro antivirus a cargo
        TiempoReal  = [bool]$mp.RealTimeProtectionEnabled
        DiasFirmas  = [int]$mp.AntivirusSignatureAge   # 65535 si nunca se actualizaron
        FechaFirmas = $mp.AntivirusSignatureLastUpdated
    }
}

# Version de Windows legible: "Windows 11 26H2" y la compilacion completa
function Get-VersionWindows {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    if (-not $cv) { return $null }
    # Windows 11 sigue diciendo "Windows 10" en ProductName; se distingue por la compilacion
    $nombre = if ([int]$cv.CurrentBuild -ge 22000) { 'Windows 11' } else { 'Windows 10' }
    [pscustomobject]@{
        Nombre      = "$nombre $($cv.DisplayVersion)".Trim()
        Compilacion = "$($cv.CurrentBuild).$($cv.UBR)"
    }
}

# Windows Update con su API oficial (la misma que usa Configuracion): actualizaciones pendientes,
# fecha de la ultima instalada y las que fallaron hace poco y no se volvieron a instalar despues.
# Solo consulta: no descarga ni instala nada. La busqueda puede tardar un par de minutos.
function Get-EstadoWindowsUpdate {
    try {
        $buscador = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $cantidad = $buscador.GetTotalHistoryCount()
        $historial = if ($cantidad -gt 0) { @($buscador.QueryHistory(0, [math]::Min($cantidad, 200))) } else { @() }
        $encontradas = @($buscador.Search('IsInstalled=0 and IsHidden=0').Updates)
    } catch {
        return [pscustomobject]@{ Error = $_.Exception.Message }
    }
    # Operation 1 = instalacion. ResultCode 2 = correcta, 3 = correcta con errores, 4 = fallo.
    # Las fechas del historial vienen en hora UTC.
    $instalaciones = @($historial | Where-Object { $_.Operation -eq 1 } | ForEach-Object {
        [pscustomobject]@{ Titulo = $_.Title; Fecha = $_.Date.ToLocalTime(); Resultado = $_.ResultCode }
    })
    $correctas = @($instalaciones | Where-Object { $_.Resultado -in 2, 3 })
    # Las que fallaron en 30 dias y no se instalaron bien despues (Windows suele reintentar y lograrlo)
    $fallidas = @($instalaciones | Where-Object { $_.Resultado -eq 4 -and $_.Fecha -gt (Get-Date).AddDays(-30) } |
        Where-Object { $f = $_; -not ($correctas | Where-Object { $_.Titulo -eq $f.Titulo -and $_.Fecha -gt $f.Fecha }) } |
        Sort-Object Titulo -Unique)
    [pscustomobject]@{
        Error           = $null
        # BrowseOnly = opcional (vistas previas, algunos drivers): Windows no las instala solo
        Pendientes      = @($encontradas | Where-Object { -not $_.BrowseOnly } | ForEach-Object { $_.Title })
        Opcionales      = @($encontradas | Where-Object { $_.BrowseOnly } | ForEach-Object { $_.Title })
        UltimaInstalada = ($correctas | Sort-Object Fecha | Select-Object -Last 1).Fecha
        Fallidas        = @($fallidas | ForEach-Object { $_.Titulo })
    }
}

# Empieza la consulta de Windows Update en segundo plano (Start-Job): la busqueda tarda 30-60 s esperando a
# Microsoft y asi corre mientras se hacen otros pasos. El trabajo es otro proceso: se le pasa la funcion.
function Start-ConsultaWindowsUpdate {
    $definicion = (Get-Command Get-EstadoWindowsUpdate).Definition
    Start-Job -ErrorAction SilentlyContinue -ScriptBlock (
        [scriptblock]::Create("function Get-EstadoWindowsUpdate {$definicion}`nGet-EstadoWindowsUpdate"))
}

# Dispositivos con problema (los del signo amarillo en el Administrador de dispositivos), a partir de los
# objetos de Win32_PnPEntity. ConfigManagerErrorCode 0 = funciona. No se cuentan 22 (deshabilitado a
# proposito) ni 45 (no esta conectado ahora): son normales.
# La coma de "return ," evita que una lista vacia llegue como $null (se confundiria con "no se pudo leer").
function Select-DispositivosConProblema($dispositivos) {
    return , @($dispositivos | Where-Object { $_.ConfigManagerErrorCode -and [int]$_.ConfigManagerErrorCode -notin 22, 45 } | ForEach-Object {
        [pscustomobject]@{
            Nombre = if ($_.Name) { "$($_.Name)" } else { "$($_.PNPDeviceID)" }
            Codigo = [int]$_.ConfigManagerErrorCode
            Clase  = "$($_.PNPClass)"
            Id     = "$($_.PNPDeviceID)"
        }
    })
}

# Que significa el codigo de problema, en pocas palabras (los mas comunes; el resto, "codigo N")
function Get-TextoProblemaDispositivo($codigo) {
    $textos = @{
        1 = 'mal configurado'; 3 = 'driver danado o sin memoria'; 10 = 'no puede iniciar'
        12 = 'sin recursos libres'; 14 = 'necesita reiniciar'; 18 = 'hay que reinstalar el driver'
        19 = 'configuracion danada'; 24 = 'no esta o le faltan drivers'; 28 = 'sin driver'
        31 = 'el driver no carga'; 39 = 'driver danado o falta'; 43 = 'Windows lo detuvo porque informo un fallo'
        48 = 'driver bloqueado por problemas conocidos'; 52 = 'driver sin firma valida'
    }
    if ($textos.ContainsKey([int]$codigo)) { $textos[[int]$codigo] } else { "codigo $codigo" }
}

# Lista de dispositivos con problema; $null si no se pudo leer
function Get-DispositivosConProblema {
    $todos = @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue -ErrorVariable errPnp)
    if ($errPnp -or -not $todos) { return $null }
    return , (Select-DispositivosConProblema $todos)
}

# Firewall, control de cuentas (UAC), Arranque seguro y cifrado del disco C: (BitLocker)
function Get-EstadoSeguridad($esAdmin) {
    $nombresRed = @{ Domain = 'dominio'; Private = 'privada'; Public = 'publica' }
    $perfiles = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue)
    $uac = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue).EnableLUA
    $arranque = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue).UEFISecureBootEnabled
    # BitLocker solo se puede leer como administrador (y en Windows Home no existe el comando)
    $cifrado = $null
    if ($esAdmin -and (Get-Command Get-BitLockerVolume -ErrorAction SilentlyContinue)) {
        $v = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction SilentlyContinue
        if ($v) { $cifrado = "$($v.ProtectionStatus)" -eq 'On' }
    }
    [pscustomobject]@{
        FirewallLeido    = $perfiles.Count -gt 0
        FirewallApagado  = @($perfiles | Where-Object { "$($_.Enabled)" -eq 'False' } | ForEach-Object { $nombresRed["$($_.Name)"] })
        UacActivo        = $uac -ne 0       # sin el valor, Windows lo tiene activo
        ArranqueSeguro   = if ($null -eq $arranque) { $null } else { $arranque -eq 1 }   # $null: equipo sin UEFI
        DiscoCifrado     = $cifrado
    }
}

# Respaldo de los archivos personales: si Documentos y Escritorio estan dentro de OneDrive (y OneDrive
# abierto para que sincronice) o si el Historial de archivos esta configurado. Ademas, el punto de
# restauracion mas reciente (solo administrador).
function Get-EstadoRespaldo($esAdmin) {
    $raicesOneDrive = @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial) | Where-Object { $_ } | Select-Object -Unique
    $carpetas = @{ Documentos = [Environment]::GetFolderPath('MyDocuments'); Escritorio = [Environment]::GetFolderPath('Desktop') }
    $enOneDrive = @($carpetas.Keys | Where-Object {
        $ruta = $carpetas[$_]; [bool]($raicesOneDrive | Where-Object { $ruta.StartsWith("$_\", 'OrdinalIgnoreCase') })
    })
    $punto = $null
    if ($esAdmin) {
        $p = Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber | Select-Object -Last 1
        if ($p) { $punto = $p.ConvertToDateTime($p.CreationTime) }
    }
    [pscustomobject]@{
        EnOneDrive         = $enOneDrive | Sort-Object
        OneDriveAbierto    = [bool](Get-Process OneDrive -ErrorAction SilentlyContinue)
        HistorialArchivos  = Test-Path "$env:LOCALAPPDATA\Microsoft\Windows\FileHistory\Configuration\Config1.xml"
        UltimoPunto        = $punto
    }
}

# Datos de salud del equipo. Lo que requiere administrador queda en $null si no lo es.
# Deja el detalle en el log (lo que no cabe en el resumen: titulos de actualizaciones, etc.)
# $wu: resultado de Get-EstadoWindowsUpdate ya consultado en segundo plano; sin el, se consulta aqui.
# Discos fisicos internos que no son el de C:. Fuera los USB y tarjetas (se conectan y desconectan) y los
# discos virtuales conectados (un .vhdx de WSL, Docker o Hyper-V): no son hardware del equipo.
function Select-OtrosDiscos($discos, $numeroSistema) {
    $externos = 'USB', 'SD', 'MMC', 'File Backed Virtual', 'Virtual'
    return , @($discos | Where-Object { $_ -and "$($_.DeviceId)" -ne "$numeroSistema" -and "$($_.BusType)" -notin $externos } |
        Sort-Object { [int]"$($_.DeviceId)" })
}

# Los demas discos internos (D:, E:...), solo lectura: estado, contadores (admin) y espacio de sus unidades.
# $null si no se pudo leer la lista de discos; lista vacia si C: es el unico.
function Get-OtrosDiscos($discoC, $esAdmin) {
    $todos = @(Get-PhysicalDisk -ErrorAction SilentlyContinue -ErrorVariable errDiscos)
    if ($errDiscos -or -not $discoC) { Log "  no se pudo leer la lista de discos" DarkYellow; return $null }
    $resultado = foreach ($disco in (Select-OtrosDiscos $todos $discoC.DeviceId)) {
        $volumenes = @(Get-Partition -DiskNumber ([int]"$($disco.DeviceId)") -ErrorAction SilentlyContinue |
            Where-Object { $_.DriveLetter } | ForEach-Object {
                $v = $_ | Get-Volume -ErrorAction SilentlyContinue
                if ($v -and $v.Size -gt 0) {
                    [pscustomobject]@{ Letra = "$($_.DriveLetter):"; Libre = [double]$v.SizeRemaining; Tamano = [double]$v.Size; Salud = "$($v.HealthStatus)" }
                }
            })
        $fiabilidad = if ($esAdmin) { $disco | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue }
        Log ("  otro disco: {0} ({1}, {2}, {3}), {4}" -f $disco.FriendlyName, $disco.MediaType, $disco.BusType, (Format-Tamano $disco.Size), $disco.HealthStatus) DarkGray
        foreach ($v in $volumenes) { Log ("    {0} {1} libres de {2}, {3}" -f $v.Letra, (Format-Tamano $v.Libre), (Format-Tamano $v.Tamano), $v.Salud) DarkGray }
        [pscustomobject]@{ Disco = $disco; Fiabilidad = $fiabilidad; Volumenes = $volumenes }
    }
    return , @($resultado)
}

function Get-SaludEquipo($discoC, $esAdmin, $wu = $null) {
    # Bateria (solo portatiles): capacidad actual frente a la de fabrica, segun el informe de Windows
    $bateria = $null
    if (Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue) {
        $xml = Join-Path $env:TEMP 'bateria_limpieza.xml'
        powercfg /batteryreport /xml /output $xml | Out-Null
        try {
            $b = ([xml](Get-Content $xml -Raw)).BatteryReport.Batteries.Battery | Select-Object -First 1
            if ([double]$b.DesignCapacity -gt 0) {
                $bateria = [pscustomobject]@{
                    Salud  = [math]::Round(100 * [double]$b.FullChargeCapacity / [double]$b.DesignCapacity)
                    Ciclos = $b.CycleCount
                }
            }
        } catch { }
        Remove-Item $xml -ErrorAction SilentlyContinue
    }

    $winre = $null
    $sistemaArchivos = $null
    if ($esAdmin) {
        $winre = Get-EstadoWinRE ((& reagentc.exe /info 2>$null) -join "`n")
        # Revision en linea del sistema de archivos (como chkdsk /scan): no pide reiniciar ni desconecta C:,
        # pero NTFS corrige en el momento lo que puede (eventos 130 de Ntfs); lo que necesita C: libre
        # queda anotado para chkdsk /spotfix
        Log "  revisando el sistema de archivos de C: (en linea, sin reiniciar; puede tardar unos minutos)..."
        $r = Repair-Volume -DriveLetter C -Scan -ErrorAction SilentlyContinue -ErrorVariable errVolumen
        $sistemaArchivos = if ($errVolumen) { $null } else { "$r" }
        Log "  sistema de archivos: $(if ($sistemaArchivos) { $sistemaArchivos } else { 'no se pudo revisar' })" DarkGray
        # Si quedo algo pendiente, el detalle (que carpeta, que tipo de error) esta en el informe que
        # deja la revision en el registro Application (Chkdsk, evento 26226): al log las lineas de problemas
        if ($sistemaArchivos -and $sistemaArchivos -ne 'NoErrorsFound') {
            $informe = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Chkdsk'; Id = 26226; StartTime = (Get-Date).AddMinutes(-15) } -MaxEvents 1 -ErrorAction SilentlyContinue
            if ($informe) {
                @($informe.Message -split "`r?`n" | Where-Object { $_ -match '\$I30|\$FILE_NAME|\$MFT|\$Bitmap|cl.ster' } |
                    ForEach-Object { $_.Trim() } | Select-Object -Unique -First 5) | ForEach-Object { Log "    $_" DarkGray }
            }
            # Lo que queda pendiente solo se repara con C: libre (reiniciando): el script no reinicia, asi
            # que el log deja el proceso. El modo de recuperacion hizo falta el 26/11/2026: chkdsk.exe daba
            # "Acceso denegado" y la reparacion al arrancar no terminaba nunca.
            if ($sistemaArchivos -notmatch 'Fixed' -or $sistemaArchivos -match 'SpotFix') {
                $comando = if ($sistemaArchivos -match 'SpotFix') { 'chkdsk C: /spotfix' } else { 'chkdsk C: /f' }
                Log "  para repararlo (a mano, necesita reiniciar):" DarkYellow
                Log "    1. PowerShell como administrador: $comando, responder S y reiniciar" DarkYellow
                Log "    2. si chkdsk da 'Acceso denegado' o la reparacion al arrancar no termina: modo de recuperacion >" DarkYellow
                Log "       Solucionar problemas > Opciones avanzadas > Simbolo del sistema > chkdsk C: /f (confirmar la letra con dir C:\Windows)" DarkYellow
                Log "    3. comprobar: Repair-Volume -DriveLetter C -Scan debe decir NoErrorsFound (README, 'Reparar el disco')" DarkYellow
            }
        }
    }

    $version = Get-VersionWindows
    if ($version) { Log "  $($version.Nombre), compilacion $($version.Compilacion)" DarkGray }
    if ($wu) {
        Log "  Windows Update: consultado en segundo plano mientras corrian los pasos anteriores (solo consulta)" DarkGray
    } else {
        Log "  consultando Windows Update (solo consulta, no instala nada)..."
        $wu = Get-EstadoWindowsUpdate
    }
    if ($wu.Error) {
        Log "  no se pudo consultar Windows Update: $($wu.Error)" DarkYellow
    } else {
        Log "  Windows Update: $($wu.Pendientes.Count) pendiente(s), $($wu.Opcionales.Count) opcional(es)" DarkGray
        foreach ($t in $wu.Pendientes) { Log "    pendiente: $t" DarkGray }
        foreach ($t in $wu.Opcionales) { Log "    opcional: $t" DarkGray }
        foreach ($t in $wu.Fallidas) { Log "    fallo y no se volvio a instalar: $t" DarkYellow }
        if ($wu.UltimaInstalada) { Log ("  ultima actualizacion instalada: {0:dd/MM/yyyy HH:mm}" -f $wu.UltimaInstalada) DarkGray }
    }

    $hardware = Get-ErroresHardware 30
    if ($hardware -and ($hardware.Graves + $hardware.Corregidos) -gt 0) {
        Log "  errores de hardware (WHEA) en 30 dias: $($hardware.Graves) grave(s), $($hardware.Corregidos) corregido(s)" DarkYellow
    }

    # Arranque: el registro de rendimiento solo se puede leer como administrador
    $arranque = $null
    $retrasos = $null
    if ($esAdmin) {
        $eventosArranque = Get-EventosArranque 120
        if ($null -eq $eventosArranque) { Log "  no se pudo leer el registro de arranques (Diagnostics-Performance)" DarkYellow }
        else {
            $arranque = Get-ResumenArranque $eventosArranque
            $retrasos = Select-RetrasosArranque $eventosArranque 30
            if ($arranque) {
                Log ("  arranque: ultimo {0:N0} s; mediana 30 dias {1}; 30-120 dias atras {2}" -f $arranque.Ultimo,
                    $(if ($arranque.Mediana) { '{0:N0} s ({1} arranques)' -f $arranque.Mediana, $arranque.Cantidad } else { 'sin datos suficientes' }),
                    $(if ($arranque.MedianaAntes) { '{0:N0} s' -f $arranque.MedianaAntes } else { 'sin datos' })) DarkGray
            }
            foreach ($r in $retrasos) { Log ("  retraso el arranque (30 dias): {0} ({1}), +{2:N1} s en {3} arranque(s)" -f $r.Nombre, $r.Tipo, $r.Segundos, $r.Veces) DarkGray }
        }
    }

    $plan = ConvertFrom-PlanEnergia ((& powercfg.exe /getactivescheme 2>$null) -join ' ')
    if ($plan) { Log "  plan de energia: $($plan.Nombre) ($($plan.Guid))" DarkGray }
    $appsQueFallan = Get-AppsQueFallan 7
    foreach ($a in $appsQueFallan) { Log "  se cerro sola o se colgo en 7 dias: $($a.App) ($($a.Veces) veces)" DarkGray }
    $pruebaMemoria = Get-UltimaPruebaMemoria
    if ($pruebaMemoria) { Log ("  ultima prueba de memoria de Windows: {0:dd/MM/yyyy}, {1}" -f $pruebaMemoria.Fecha, $(if ($pruebaMemoria.ConErrores) { 'CON errores' } else { 'sin errores' })) DarkGray }
    # Archivo de hibernacion: ocupa una parte de la RAM en C: (solo informa)
    $hiberfil = Get-Item -LiteralPath "$env:SystemDrive\hiberfil.sys" -Force -ErrorAction SilentlyContinue
    $hibernacion = if ($hiberfil) {
        [pscustomobject]@{ Bytes = [double]$hiberfil.Length; RamBytes = [double](Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).TotalPhysicalMemory }
    }

    $dispositivos = Get-DispositivosConProblema
    if ($null -eq $dispositivos) { Log "  no se pudo leer la lista de dispositivos" DarkYellow }
    foreach ($d in $dispositivos) {
        Log "  dispositivo con problema: $($d.Nombre) (codigo $($d.Codigo): $(Get-TextoProblemaDispositivo $d.Codigo); clase $($d.Clase); $($d.Id))" DarkYellow
    }

    [pscustomobject]@{
        Bateria           = $bateria
        Fiabilidad        = if ($esAdmin) { $discoC | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue } else { $null }
        OtrosDiscos       = Get-OtrosDiscos $discoC $esAdmin
        SistemaArchivos   = $sistemaArchivos
        WinRE             = $winre
        Version           = $version
        WindowsUpdate     = $wu
        Cuelgues          = Get-CuelguesRecientes 30
        Hardware          = $hardware
        Dispositivos      = $dispositivos
        Arranque          = $arranque
        RetrasosArranque  = $retrasos
        PlanEnergia       = $plan
        AppsQueFallan     = $appsQueFallan
        PruebaMemoria     = $pruebaMemoria
        Hibernacion       = $hibernacion
        Defender          = Get-EstadoDefender
        Seguridad         = Get-EstadoSeguridad $esAdmin
        Respaldo          = Get-EstadoRespaldo $esAdmin
        # Con el Inicio rapido activo, Apagar no reinicia Windows de verdad: esta fecha solo cambia al Reiniciar
        UltimoArranque    = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime
        ReinicioPendiente = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    }
}
