# Limpieza de Windows - se ejecuta desde limpiar.bat
$ErrorActionPreference = 'Continue'
# Sin permisos de administrador no se hace nada: la mayoria de los pasos los necesitan y una limpieza
# a medias deja el resumen y el historial incompletos. Se sale antes de Start-Transcript para no
# reemplazar el log de la ejecucion anterior. limpiar.bat ya pide el permiso (UAC).
$esAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $esAdmin) {
    Write-Host 'Sin permisos de administrador: no se ejecuto la limpieza.' -ForegroundColor Red
    Write-Host 'Abrela con limpiar.bat (o el acceso directo del Escritorio) y acepta el permiso de Windows.' -ForegroundColor Gray
    Read-Host 'Presiona Enter para cerrar' | Out-Null
    exit 1
}

# Un solo log: cada ejecucion reemplaza al anterior
$logFile = Join-Path $PSScriptRoot 'limpieza.log'
Start-Transcript -Path $logFile | Out-Null

# Modulos: resumen final (consola + HTML), datos de salud, envio por correo e historial de ejecuciones
. (Join-Path $PSScriptRoot 'lib\resumen.ps1')
. (Join-Path $PSScriptRoot 'lib\salud.ps1')
. (Join-Path $PSScriptRoot 'lib\correo.ps1')
. (Join-Path $PSScriptRoot 'lib\historial.ps1')
$archivoHistorial = Join-Path $PSScriptRoot 'historial.csv'

function Log($msg, $color = 'Gray') {
    Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $msg) -ForegroundColor $color
}

# Cuanto tarda cada paso (segundos, por numero de paso) para el historial y el resumen. Start-Paso cierra
# el paso anterior y anuncia el nuevo; Stop-Paso cierra el ultimo.
$duracionPasos = [ordered]@{}
$script:pasoActual = $null
function Start-Paso($numero, $mensaje) {
    Stop-Paso
    $script:pasoActual = $numero
    $script:inicioPaso = Get-Date
    Log $mensaje Yellow
}
function Stop-Paso {
    if ($null -eq $script:pasoActual) { return }
    $script:duracionPasos["$($script:pasoActual)"] = [int][math]::Round(((Get-Date) - $script:inicioPaso).TotalSeconds)
    $script:pasoActual = $null
}

# Edicion rapida (QuickEdit) de la consola: un clic en la ventana la pone en "Seleccionar" y el
# siguiente Write-Host se queda esperando hasta Enter o Esc, asi que la limpieza se detiene sin avisar
# (el 26/11/2026 quedo 10 minutos parada en el paso 17). Se apaga mientras corre y se devuelve al final.
# 0x40 = ENABLE_QUICK_EDIT_MODE; 0x80 = ENABLE_EXTENDED_FLAGS (sin ella Windows ignora el cambio).
function Get-ModoSinEdicionRapida([uint32]$modo) {
    return [uint32](($modo -bor 0x80) -band (-bnot 0x40))
}

# Devuelve el modo que tenia la consola (para Restore-ModoConsola) o $null si no se pudo cambiar
function Disable-EdicionRapida {
    try {
        if (-not ('Limpieza.Consola' -as [type])) {
            Add-Type -Namespace Limpieza -Name Consola -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
'@
        }
        $entrada = [Limpieza.Consola]::GetStdHandle(-10)
        $modo = [uint32]0
        if (-not [Limpieza.Consola]::GetConsoleMode($entrada, [ref]$modo)) { return $null }
        if (-not [Limpieza.Consola]::SetConsoleMode($entrada, (Get-ModoSinEdicionRapida $modo))) { return $null }
        return $modo
    } catch { return $null }
}

function Restore-ModoConsola($modo) {
    if ($null -eq $modo) { return }
    try { [void][Limpieza.Consola]::SetConsoleMode([Limpieza.Consola]::GetStdHandle(-10), [uint32]$modo) } catch { }
}

# Se apaga lo antes posible, no despues de las preguntas: mientras se reunen los datos de las preguntas
# (WSL, Docker, papelera...) un clic dejaba la ventana parada en "Seleccionar" con solo el recuadro a
# la vista, sin decir por que (07/12/2026). Read-Host funciona igual sin la edicion rapida.
$modoConsola = Disable-EdicionRapida

# Espera un trabajo en segundo plano (Start-Job) hasta $segundos y lo quita. Devuelve Ok, Resultado
# (lo que devolvio el trabajo) y Error. Si no termina a tiempo se detiene (nada externo traba la
# ejecucion para siempre); quien lo llama repite la consulta en primer plano si falla.
function Receive-TrabajoConLimite($trabajo, $segundos) {
    if (-not $trabajo) { return [pscustomobject]@{ Ok = $false; Resultado = $null; Error = 'no se pudo iniciar' } }
    if (-not (Wait-Job $trabajo -Timeout $segundos)) {
        Stop-Job $trabajo
        Remove-Job $trabajo -Force
        return [pscustomobject]@{ Ok = $false; Resultado = $null; Error = "no termino en $segundos s" }
    }
    $resultado = @(Receive-Job $trabajo -ErrorAction SilentlyContinue -ErrorVariable errTrabajo)
    $estado = "$($trabajo.State)"
    Remove-Job $trabajo -Force
    if ($estado -ne 'Completed') {
        $motivo = if ($errTrabajo) { $errTrabajo[0].Exception.Message } else { "estado $estado" }
        return [pscustomobject]@{ Ok = $false; Resultado = $null; Error = $motivo }
    }
    return [pscustomobject]@{ Ok = $true; Resultado = $resultado; Error = $null }
}


# Recorre una carpeta y todo lo que tiene dentro (archivos y subcarpetas), sin seguir enlaces.
# Reemplaza a Get-ChildItem -Recurse: en PS 5.1, si una subcarpeta desaparece mientras la recorre
# (en %TEMP% pasa todo el tiempo), lanza Win32Exception "The system cannot find the file specified"
# aunque tenga -ErrorAction SilentlyContinue, y el error rojo queda en pantalla y en el log.
# Aqui cada carpeta se lista por separado, y una que ya no existe es un error comun que se ignora.
function Get-ContenidoRecursivo($path, [int]$Profundidad = [int]::MaxValue) {
    $pendientes = New-Object System.Collections.Generic.Stack[object]
    $pendientes.Push(@($path, 0))
    while ($pendientes.Count -gt 0) {
        $carpeta, $nivel = $pendientes.Pop()
        foreach ($item in Get-ChildItem -LiteralPath $carpeta -Force -ErrorAction SilentlyContinue) {
            $item
            $esEnlace = $item.Attributes -band [IO.FileAttributes]::ReparsePoint
            if ($item.PSIsContainer -and -not $esEnlace -and $nivel -lt $Profundidad) {
                $pendientes.Push(@($item.FullName, ($nivel + 1)))
            }
        }
    }
}

function Get-FolderSize($path) {
    (Get-ContenidoRecursivo $path | Where-Object { -not $_.PSIsContainer } | Measure-Object Length -Sum).Sum
}

# Bytes que ocupan los puntos de restauracion (instantaneas) de C:, o $null si no se pudo leer (necesita
# administrador). Crecen mientras la limpieza cambia archivos de Windows (DISM, SFC, instaladores), y eso
# baja el espacio libre: el 27/11/2026, en otro equipo, C: termino con 5,5 GB menos y el resumen no lo explicaba.
function Get-EspacioPuntos {
    $vol = Get-CimInstance Win32_Volume -Filter "DriveLetter='C:'" -ErrorAction SilentlyContinue
    $sombras = @(Get-CimInstance Win32_ShadowStorage -ErrorAction SilentlyContinue -ErrorVariable errSombra)
    if (-not $vol -or $errSombra) { return $null }
    return [double](@($sombras | Where-Object { $_.Volume.DeviceID -eq $vol.DeviceID }) | Measure-Object UsedSpace -Sum).Sum
}

# Indica si un archivo o carpeta se uso despues de $limite (en una carpeta mira todo su contenido;
# se detiene en el primer archivo reciente que encuentra)
function Test-Reciente($item, $limite) {
    if ($item.LastWriteTime -gt $limite) { return $true }
    if (-not $item.PSIsContainer) { return $false }
    $reciente = Get-ContenidoRecursivo $item.FullName |
        Where-Object { -not $_.PSIsContainer -and $_.LastWriteTime -gt $limite } | Select-Object -First 1
    return [bool]$reciente
}

# Borra el contenido de una carpeta (no la carpeta) y devuelve los MB liberados.
# Con -HorasMinimas solo borra lo que no se modifico en ese tiempo: en las carpetas temporales
# hay archivos de programas que estan trabajando ahora mismo (instaladores, Docker, etc.) y que
# no siempre estan bloqueados; borrarlos puede romper esos programas.
function Clear-Folder($path, $HorasMinimas = 0) {
    $antes = Get-FolderSize $path
    $borrados = 0; $omitidos = 0; $recientes = 0
    $limite = (Get-Date).AddHours(-$HorasMinimas)
    foreach ($item in Get-ChildItem $path -Force -ErrorAction SilentlyContinue) {
        if ($HorasMinimas -gt 0 -and (Test-Reciente $item $limite)) {
            $recientes++
            continue
        }
        # SilentlyContinue + ErrorVariable para que el error no ensucie el log
        Remove-Item $item.FullName -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable err
        if ($err) {
            Log "  en uso, omitido: $($item.Name)" DarkYellow
            $omitidos++
        } else {
            Log "  borrado: $($item.Name)" DarkGray
            $borrados++
        }
    }
    # Max(0): si un programa escribe en la carpeta mientras tanto, no mostrar negativos
    $liberado = [math]::Round([math]::Max([double]0, $antes - (Get-FolderSize $path)) / 1MB, 2)
    $textoRecientes = if ($HorasMinimas -gt 0) { ", $recientes conservados por ser de las ultimas $HorasMinimas h" } else { '' }
    Log "  $borrados borrados, $omitidos omitidos$textoRecientes, $(Format-Tamano ($liberado * 1MB) -Detalle) liberados" Green
    return $liberado
}

# Ejecuta una herramienta de consola (dism, sfc) mostrando su salida en el log.
# Devuelve el codigo de salida.
function Invoke-Herramienta($exe, $argumentos, [switch]$Unicode, [System.Collections.Generic.List[string]]$Salida) {
    # sfc escribe en UTF-16: sin esto su salida sale con caracteres raros
    $encAnterior = [Console]::OutputEncoding
    if ($Unicode) { [Console]::OutputEncoding = [Text.Encoding]::Unicode }
    $ultimaDecena = -1
    try {
        & $exe @argumentos | ForEach-Object {
            # Las barras de progreso reescriben la linea con `r: quedarse con el ultimo estado
            $linea = $_ -split "`r" | Where-Object { $_.Trim() } | Select-Object -Last 1
            if (-not $linea) { return }
            # Con -Salida, quien llama recibe todas las lineas (tambien las de progreso que no van al log)
            if ($null -ne $Salida) { $Salida.Add($linea.Trim()) }
            # Progreso: registrar solo cada 10% para no llenar el log de cientos de lineas
            if ($linea -match '(\d+)[\.,]?\d*\s*%') {
                $decena = [math]::Floor([int]$Matches[1] / 10)
                if ($decena -le $ultimaDecena) { return }
                $ultimaDecena = $decena
            }
            Log "  $($linea.Trim())" DarkGray
        }
    } finally {
        [Console]::OutputEncoding = $encAnterior
    }
    return $LASTEXITCODE
}

# Puntos de restauracion que habia al empezar ($inicio) y ya no estan ($ahora), comparados por SequenceNumber.
# El paso 15 lo mira antes de borrar nada, asi que los quito Windows. Caso real del 04/12/2026 en otro equipo:
# los puntos bajaron de 2,70 a 0,98 GB, el paso 15 encontro solo el nuevo y no hubo evento volsnap 33.
function Select-PuntosQuitados($inicio, $ahora) {
    $siguen = @($ahora | ForEach-Object { [long]$_.SequenceNumber })
    return , @($inicio | Where-Object { $_ -and [long]$_.SequenceNumber -notin $siguen })
}

# Resultado de "sfc /scannow" leido de su texto (su codigo de salida no distingue los casos), en espanol o
# en ingles: 'SinProblemas', 'Reparado', 'NoReparado', 'NoTermino' o $null si no se reconoce. Los .ps1 son
# solo ASCII: las letras con tilde van como "." en las expresiones. Antes el resultado solo quedaba en el log:
# el 04/12/2026, en otro equipo, SFC reparo archivos danados y el resumen no lo decia.
function ConvertFrom-ResultadoSfc($lineas) {
    $texto = @($lineas) -join ' '
    if ($texto -match 'unable to fix|no pudo (corregir|reparar)') { return 'NoReparado' }
    if ($texto -match 'successfully repaired|los repar. correctamente') { return 'Reparado' }
    if ($texto -match 'did not find any integrity violations|no encontr. ninguna (infracci.n|infracciones|violaci.n)') { return 'SinProblemas' }
    if ($texto -match 'could not perform|could not start|repair pending|no pudo (realizar|iniciar)|reparaci.n del sistema pendiente') { return 'NoTermino' }
    return $null
}

# Lineas de Optimize-Volume -ReTrim -Verbose que van al log: sin las de progreso ("NN% completado",
# "NN% complete..." segun el idioma de Windows) ni las vacias. El informe final llega en un solo
# mensaje con saltos de linea y tabuladores: se parte para que cada linea lleve su hora.
function ConvertFrom-SalidaTrim($mensajes) {
    foreach ($m in $mensajes) {
        foreach ($linea in "$m" -split "`r?`n") {
            $linea = ($linea -replace "`t", '  ').TrimEnd()
            if ($linea.Trim() -and $linea -notmatch '\d+\s*%') { $linea }
        }
    }
}

# Indica si un programa de inicio esta habilitado (el Administrador de tareas
# guarda los deshabilitados en StartupApproved con el primer byte impar)
function Test-InicioHabilitado($cmd) {
    $sub = switch -Wildcard ($cmd.Location) {
        '*Startup'      { 'StartupFolder' }
        '*Wow6432Node*' { 'Run32' }
        default         { 'Run' }
    }
    $hive = if ($cmd.Location -like 'HKLM*' -or $cmd.Location -eq 'Common Startup') { 'HKLM:' } else { 'HKCU:' }
    $nombre = if ($sub -eq 'StartupFolder') { $cmd.Command } else { $cmd.Name }
    $clave = "$hive\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\$sub"
    $valor = (Get-ItemProperty $clave -Name $nombre -ErrorAction SilentlyContinue).$nombre
    return -not ($valor -and ($valor[0] % 2 -eq 1))
}

# Discos virtuales (.vhdx) de las distribuciones WSL registradas y los datos de Docker.
# Estos archivos crecen pero nunca se achican solos.
function Get-DiscosVirtuales {
    $lxss = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    foreach ($d in Get-ChildItem $lxss -ErrorAction SilentlyContinue) {
        $p = Get-ItemProperty $d.PSPath
        if (-not $p.BasePath) { continue }   # distribucion registrada a medias
        $vhd = Join-Path ($p.BasePath -replace '^\\\\\?\\', '') $(if ($p.VhdFileName) { $p.VhdFileName } else { 'ext4.vhdx' })
        if (Test-Path $vhd) { [pscustomobject]@{ Nombre = $p.DistributionName; Ruta = $vhd } }
    }
    $docker = "$env:LOCALAPPDATA\Docker\wsl\disk\docker_data.vhdx"
    if (Test-Path $docker) { [pscustomobject]@{ Nombre = 'Docker (datos)'; Ruta = $docker } }
}

# Nombres de distro de la salida de "wsl -l --running -q". Sin WSL_UTF8 llega en UTF-16 leido como
# ANSI (un caracter nulo entre letras), asi que se quitan los nulos. Solo cuentan los nombres
# registrados: cualquier otra linea (un mensaje de "no hay distribuciones", vacias) se descarta.
function ConvertFrom-DistrosEnMarcha($lineas, $registradas) {
    return , @(foreach ($l in $lineas) {
        $nombre = ("$l" -replace "`0", '').Trim()
        if ($nombre -and $nombre -in $registradas) { $nombre }
    })
}

# Distros WSL en marcha ahora (lista vacia si ninguna). Solo consulta: no enciende WSL.
function Get-DistrosEnMarcha {
    $registradas = @(foreach ($d in Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss -ErrorAction SilentlyContinue) {
        (Get-ItemProperty $d.PSPath).DistributionName
    })
    $antes = $env:WSL_UTF8
    $env:WSL_UTF8 = '1'
    try { $lineas = @(& wsl.exe -l --running -q 2>$null) } finally { $env:WSL_UTF8 = $antes }
    return , (ConvertFrom-DistrosEnMarcha $lineas $registradas)
}

# Compacta un .vhdx con diskpart (solo lectura + compact). Si falla, lo desconecta para no dejarlo
# conectado. Devuelve el codigo de diskpart y sus dos ultimas lineas utiles.
function Invoke-CompactarVhdx($ruta) {
    $guion = Join-Path $env:TEMP 'compactar_vhdx.txt'
    Set-Content $guion -Encoding ASCII -Value @(
        "select vdisk file=`"$ruta`"", 'attach vdisk readonly', 'compact vdisk', 'detach vdisk')
    $salida = & diskpart.exe /s $guion 2>&1
    $codigo = $LASTEXITCODE
    if ($codigo -ne 0) {
        Set-Content $guion -Encoding ASCII -Value @("select vdisk file=`"$ruta`"", 'detach vdisk')
        & diskpart.exe /s $guion 2>&1 | Out-Null
    }
    Remove-Item $guion -ErrorAction SilentlyContinue
    $error1 = @($salida | Where-Object { "$_".Trim() } | Select-Object -Last 2) -join ' '
    return [pscustomobject]@{ Codigo = $codigo; Error = $error1 }
}

# Apaga WSL y espera a que no quede ninguna distro en marcha (hasta 30 s). Devuelve las que
# siguen en marcha (vacia si se apago todo).
function Stop-Wsl {
    & wsl.exe --shutdown 2>&1 | Out-Null
    for ($i = 0; $i -lt 6; $i++) {
        Start-Sleep -Seconds 5
        $enMarcha = Get-DistrosEnMarcha
        if ($enMarcha.Count -eq 0) { break }
    }
    return , $enMarcha
}

# Indica si Docker esta instalado y su motor en marcha (si Docker Desktop esta cerrado no se puede limpiar)
function Test-DockerActivo {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { return $false }
    & docker info --format '{{.ServerVersion}}' 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# Imagenes de Docker con nombre que no usa ningun contenedor (ni siquiera uno detenido).
# Las huerfanas (<none>) no se incluyen: esas las borra 'docker image prune' sin preguntar.
function Get-ImagenesDockerSinUso {
    $contenedores = @(& docker ps -a -q --no-trunc 2>$null)
    $usadas = if ($contenedores) { @(& docker inspect --format '{{.Image}}' @contenedores 2>$null) } else { @() }
    foreach ($linea in & docker images --no-trunc --format '{{.ID}}|{{.Repository}}:{{.Tag}}' 2>$null) {
        $id, $nombre = "$linea" -split '\|', 2
        if (-not $nombre -or $nombre -like '*<none>*' -or $id -in $usadas) { continue }
        [pscustomobject]@{
            Id     = $id
            Nombre = $nombre
            Bytes  = [double](& docker image inspect --format '{{.Size}}' $id 2>$null)
        }
    }
}

# Convierte un tamano como lo escribe Docker ("22.04MB", "1.368GB", "0B") a bytes.
# Docker usa unidades decimales (1 kB = 1000 B).
function ConvertFrom-TamanoDocker($texto) {
    if ("$texto" -notmatch '([\d\.]+)\s*(B|kB|KB|MB|GB|TB)\b') { return 0 }
    $factor = switch ($Matches[2]) { 'B' { 1 } { $_ -in 'kB', 'KB' } { 1e3 } 'MB' { 1e6 } 'GB' { 1e9 } 'TB' { 1e12 } }
    return [double]$Matches[1] * $factor
}

# Cierra un programa: primero amablemente (como cerrar sus ventanas) y lo que quede abierto, a la fuerza
function Stop-Programa($proceso, $nombre) {
    Log "  cerrando $nombre..."
    Get-Process $proceso -ErrorAction SilentlyContinue | ForEach-Object { $_.CloseMainWindow() | Out-Null }
    Start-Sleep -Seconds 3
    # Lo que siga abierto (procesos en segundo plano, icono junto al reloj) se cierra a la fuerza
    Get-Process $proceso -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
}

# Carpetas de cache de tipo Chrome (Cache, Code Cache, GPUCache) dentro de los datos de una app
# hecha con Electron o WebView2. Solo esas: nunca sesiones, mensajes ni configuracion.
function Get-CarpetasCache($raiz) {
    $encontradas = @()
    $candidatas = Get-ContenidoRecursivo $raiz -Profundidad 4 |
        Where-Object { $_.PSIsContainer -and $_.Name -cin 'Cache', 'Code Cache', 'GPUCache' } | Sort-Object { $_.FullName.Length }
    foreach ($d in $candidatas) {
        # Si ya esta dentro de otra carpeta de cache encontrada, esa la incluye
        if ($encontradas | Where-Object { $d.FullName.StartsWith("$_\") }) { continue }
        $encontradas += $d.FullName
    }
    $encontradas
}

# Limpia una cache con el comando oficial de su herramienta (pnpm, go, composer...) y devuelve los MB
# liberados, medidos por lo que achico su carpeta. Con -PorEspacioLibre se miden por el espacio libre de la
# unidad: uv, conda y Bun enlazan (hardlink) sus archivos en los proyectos, y un archivo que sale de la
# cache pero sigue enlazado en un proyecto no libera nada (por la carpeta se contaria de mas).
function Invoke-LimpiezaComando($texto, $carpeta, $exe, $argumentos, [switch]$PorEspacioLibre) {
    Log "  ${texto}: $(Split-Path $exe -Leaf) $($argumentos -join ' ')"
    $unidad = if ($carpeta) { (Split-Path $carpeta -Qualifier).TrimEnd(':') } else { 'C' }
    $antes = if ($PorEspacioLibre) { (Get-PSDrive $unidad).Free } else { Get-FolderSize $carpeta }
    & $exe @argumentos 2>&1 | ForEach-Object { "$_" -replace '\x1b\[[0-9;]*m', '' } | Where-Object { $_.Trim() } |
        ForEach-Object { Log "  $($_.Trim())" DarkGray }
    if ($LASTEXITCODE -ne 0) { Log "  $exe termino con codigo $LASTEXITCODE" DarkYellow }
    $diferencia = if ($PorEspacioLibre) { (Get-PSDrive $unidad).Free - $antes } else { $antes - (Get-FolderSize $carpeta) }
    $liberado = [math]::Round([math]::Max([double]0, $diferencia) / 1MB, 2)
    Log "  $(Format-Tamano ($liberado * 1MB) -Detalle) liberados" Green
    return $liberado
}

# Restos de la ultima actualizacion grande de Windows (cambio de version): la instalacion anterior
# (Windows.old) y los archivos temporales del instalador ($WINDOWS.~BT, $WINDOWS.~WS)
function Get-RestosActualizacion {
    foreach ($n in 'Windows.old', '$WINDOWS.~BT', '$WINDOWS.~WS') {
        $ruta = Join-Path $env:SystemDrive $n
        $item = Get-Item -LiteralPath $ruta -Force -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        [pscustomobject]@{
            Nombre   = $n
            Bytes    = [double](Get-FolderSize $ruta)
            # Algo modificado en los ultimos dias: puede ser una actualizacion en curso, o la reciente
            # que todavia se podria deshacer (Windows permite volver atras durante 10 dias)
            Reciente = Test-Reciente $item (Get-Date).AddDays(-$diasRestosActualizacion)
        }
    }
}

# Ejecuta el Liberador de espacio de Windows solo con las categorias indicadas (nombres de las claves de
# VolumeCaches) y devuelve los MB liberados. Es la forma que indica Microsoft para lo que tiene permisos
# especiales o lo que Windows registra (instalacion anterior, paquetes de drivers). Se arma un perfil
# de una sola vez (/sagerun:42) y se quita al terminar, para no dejar configuracion cambiada.
$script:raizLiberador = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
$script:marcaLiberador = 'StateFlags0042'

# Quita el perfil temporal del Liberador (/sagerun:42). Devuelve las categorias que lo tenian:
# al inicio del script sirve para limpiar lo que dejo una ejecucion cortada a mitad del paso 9.
function Remove-PerfilLiberador {
    Get-ChildItem $script:raizLiberador -ErrorAction SilentlyContinue |
        Where-Object { $null -ne (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).($script:marcaLiberador) } |
        ForEach-Object {
            Remove-ItemProperty $_.PSPath -Name $script:marcaLiberador -ErrorAction SilentlyContinue
            $_.PSChildName
        }
}

function Invoke-LiberadorEspacio($categorias, $minutosMaximo = 20) {
    $libreAntes = (Get-PSDrive C).Free
    Remove-PerfilLiberador | Out-Null
    foreach ($c in $categorias | Where-Object { Test-Path "$script:raizLiberador\$_" }) {
        Set-ItemProperty "$script:raizLiberador\$c" -Name $script:marcaLiberador -Value 2 -Type DWord
    }
    # Con tiempo maximo: el 24/11/2026 el Liberador (drivers ya reemplazados) paso mas de una hora sin
    # terminar y la ejecucion quedo trabada ahi. Se espera solo al proceso del Liberador (Start-Process
    # -Wait tambien espera a cualquier proceso que este deje abierto, y eso puede no terminar nunca).
    $proceso = Start-Process cleanmgr.exe -ArgumentList '/sagerun:42' -PassThru
    if (-not $proceso.WaitForExit($minutosMaximo * 60 * 1000)) {
        Log "  el Liberador de espacio no termino en $minutosMaximo minutos: se cierra y la limpieza sigue" DarkYellow
        Stop-Process -Id $proceso.Id -Force -ErrorAction SilentlyContinue
    }
    Remove-PerfilLiberador | Out-Null
    # Se mide por el espacio libre del disco (el Liberador no informa cuanto borra)
    $liberado = [math]::Round([math]::Max([double]0, (Get-PSDrive C).Free - $libreAntes) / 1MB, 2)
    Log "  $(Format-Tamano ($liberado * 1MB) -Detalle) liberados (medido por el espacio libre del disco)" Green
    return $liberado
}

# Ejecuta un programa como root dentro de una distribucion WSL y devuelve su salida (lineas de texto).
# El codigo de salida queda en $LASTEXITCODE. LC_ALL=C deja la salida de apt en ingles (se lee igual
# sea cual sea el idioma de la distro); DEBIAN_FRONTEND y NEEDRESTART_MODE=l evitan que apt se quede
# esperando una respuesta.
function Invoke-Wsl($distro, $argumentos) {
    $encAnterior = [Console]::OutputEncoding
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    try {
        & wsl.exe -d $distro -u root --exec env LC_ALL=C DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l @argumentos 2>&1 |
            ForEach-Object { "$_" }
    } finally {
        [Console]::OutputEncoding = $encAnterior
    }
}

# Distribuciones WSL que usan apt (Ubuntu, Debian...). Las de Docker Desktop no se tocan nunca.
function Get-DistrosApt {
    foreach ($d in Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss -ErrorAction SilentlyContinue) {
        $nombre = (Get-ItemProperty $d.PSPath).DistributionName
        if (-not $nombre -or $nombre -like 'docker-desktop*') { continue }
        Invoke-Wsl $nombre @('test', '-x', '/usr/bin/apt-get') | Out-Null
        if ($LASTEXITCODE -eq 0) { $nombre }
    }
}

# Tamano en bytes de la cache de paquetes descargados de apt dentro de una distro (0 si no se puede leer)
# Sin "| Select-Object -First": corta la tuberia y mata wsl.exe antes de que restaure el modo de la
# consola, y desde ahi cada salto de linea deja de volver al inicio (texto en escalera, 26/11/2026)
function Get-CacheApt($distro) {
    $salida = @(Invoke-Wsl $distro @('du', '-sb', '/var/cache/apt/archives'))[0]
    if ("$salida" -match '^(\d+)') { return [double]$Matches[1] }
    return 0
}

# Actualiza los paquetes instalados de una distro WSL con apt y borra los paquetes descargados.
# Solo "apt-get upgrade": no instala ni quita paquetes (eso lo hace full-upgrade, que no se usa), y
# --force-confold conserva siempre los archivos de configuracion que se hayan modificado.
function Update-PaquetesWsl($distro) {
    $r = [pscustomobject]@{ Nombre = $distro; Ok = $false; Error = ''; Paquetes = @(); Retenidos = 0; CacheBytes = 0; ReposSinRespuesta = @() }
    $esperarBloqueo = @('-o', 'DPkg::Lock::Timeout=120')   # si otro apt esta trabajando, esperar hasta 2 min

    Log "  ${distro}: buscando actualizaciones (apt-get update)..."
    # --allow-releaseinfo-change-label: si un repositorio solo cambia su nombre descriptivo (paso el
    # 25/11/2026 con el PPA de PHP, que paso a "PPA for PHP (deprecated)"), apt se detiene hasta que
    # alguien lo acepte. Ese nombre no cambia lo que se instala, asi que se acepta. Los cambios de
    # origen, version o codename si siguen deteniendo el paso.
    $salida = Invoke-Wsl $distro (@('apt-get', 'update', '-q', '--allow-releaseinfo-change-label') + $esperarBloqueo)
    $codigo = $LASTEXITCODE
    $salida | Where-Object { $_ -match '^(E|W|N): ' } | ForEach-Object { Log "    $_" DarkYellow }
    # Un repositorio que no responde solo deja un "W:" y apt sigue con la lista vieja: sus paquetes
    # quedan sin revisar. El 01/12/2026 un PPA no respondio (3,5 min de espera) y el resumen no lo decia
    $r.ReposSinRespuesta = @(ConvertFrom-ReposFallidosApt $salida)
    if ($r.ReposSinRespuesta) { Log "    no respondio: $($r.ReposSinRespuesta -join ', ') (sus paquetes no se revisaron)" DarkYellow }
    if ($codigo -ne 0) {
        # Sin update no se actualiza nada, pero la cache de apt se borra igual (al final, sin riesgo)
        $ultimoError = $salida | Where-Object { $_ -match '^E: ' } | Select-Object -Last 1
        $r.Error = "apt-get update fallo (codigo $codigo)$(if ($ultimoError) { ": $ultimoError" })"
        Log "    $($r.Error)" Red
    } else {
        Update-PaquetesAptInstalados $distro $r $esperarBloqueo
    }

    # Paquetes .deb descargados: ya no hacen falta. Lo liberado queda dentro del disco virtual de la
    # distro y vuelve a Windows al compactar (paso 13)
    $cacheAntes = Get-CacheApt $distro
    Invoke-Wsl $distro @('apt-get', 'clean') | Out-Null
    $r.CacheBytes = [math]::Max([double]0, $cacheAntes - (Get-CacheApt $distro))
    Log ("    cache de apt: {0} borrados (apt-get clean)" -f (Format-Tamano $r.CacheBytes -Detalle)) DarkGray
    return $r
}

# Lee la salida de "apt-get -s upgrade" (simulacion): lineas "Inst paquete [version actual] (version nueva ...)"
# y el total "... and N not upgraded.". Devuelve Paquetes (Nombre, Instalada, Disponible) y Retenidos.
# Separada de la llamada a WSL para poder probarla con salidas reales guardadas (tests\).
function ConvertFrom-SimulacionApt($lineas) {
    $paquetes = @(foreach ($l in $lineas) {
        if ($l -match '^Inst (\S+) \[([^\]]+)\] \((\S+)') {
            [pscustomobject]@{ Nombre = $Matches[1]; Instalada = $Matches[2]; Disponible = $Matches[3] }
        }
    })
    $retenidos = 0
    $lineaTotal = $lineas | Where-Object { $_ -match 'and (\d+) not upgraded' } | Select-Object -Last 1
    if ($lineaTotal -match 'and (\d+) not upgraded') { $retenidos = [int]$Matches[1] }
    return [pscustomobject]@{ Paquetes = $paquetes; Retenidos = $retenidos }
}

# Lee la salida de "apt-get update": los repositorios que no se pudieron descargar ("W: Failed to fetch <url>").
# Devuelve un nombre corto por repositorio, sin repetir: "ppa:dueno/nombre" para los PPA de Launchpad y
# el servidor para los demas (un mismo servidor suele fallar en varias URL: jammy, jammy-updates...).
function ConvertFrom-ReposFallidosApt($lineas) {
    $repos = foreach ($l in $lineas) {
        if ("$l" -notmatch '^[WE]: Failed to fetch (\S+)') { continue }
        $url = $Matches[1]
        if ($url -match '^\w+://ppa\.launchpad(?:content)?\.net/([^/]+)/([^/]+)/') { "ppa:$($Matches[1])/$($Matches[2])" }
        elseif ($url -match '^\w+://([^/]+)') { $Matches[1] }
    }
    $repos | Select-Object -Unique
}

# Parte de Update-PaquetesWsl que corre solo si apt-get update funciono: lista lo que hay para
# actualizar, lo actualiza y anota el resultado en $r
function Update-PaquetesAptInstalados($distro, $r, $esperarBloqueo) {
    # Simulacion (no cambia nada) para saber que se va a actualizar
    $simulacion = ConvertFrom-SimulacionApt (Invoke-Wsl $distro @('apt-get', '-s', 'upgrade'))
    $paquetes = $simulacion.Paquetes
    $r.Retenidos = $simulacion.Retenidos

    if (-not $paquetes) {
        Log "    todo al dia" Green
        $r.Ok = $true
    } else {
        Log "    $($paquetes.Count) paquete(s) para actualizar:"
        foreach ($p in $paquetes) { Log "      $($p.Nombre): $($p.Instalada) -> $($p.Disponible)" DarkGray }
        Log "    actualizando (apt-get upgrade), puede tardar unos minutos..."
        $salida = Invoke-Wsl $distro (@('apt-get', 'upgrade', '-y', '-q', '-o', 'Dpkg::Options::=--force-confold') + $esperarBloqueo)
        $codigo = $LASTEXITCODE
        # De la salida de apt solo se guardan errores, avisos y el total (el resto es ruido)
        $salida | Where-Object { $_ -match '^(E|W): |^dpkg: |^\d+ upgraded, ' } | ForEach-Object { Log "    $_" DarkGray }
        if ($codigo -eq 0) {
            Log "    $($paquetes.Count) paquete(s) actualizado(s)" Green
            $r.Ok = $true
            $r.Paquetes = $paquetes
        } else {
            $ultimoError = $salida | Where-Object { $_ -match '^E: ' } | Select-Object -Last 1
            $r.Error = "apt-get upgrade fallo (codigo $codigo)$(if ($ultimoError) { ": $ultimoError" })"
            Log "    $($r.Error)" Red
        }
    }
    if ($r.Retenidos -gt 0) {
        # En Ubuntu suelen ser actualizaciones escalonadas (Ubuntu las libera de a poco) y llegan en otra
        # ejecucion; si no, son paquetes que necesitan instalar o quitar otros y no se tocan
        Log "    $($r.Retenidos) paquete(s) retenido(s) por apt: no se actualizan en esta ejecucion" DarkGray
    }
}

# Recorta una columna de una linea de tabla sin fallar si la linea es mas corta
function Get-Columna($linea, $desde, $hasta) {
    if ($desde -ge $linea.Length) { return '' }
    $largo = [math]::Min($hasta, $linea.Length) - $desde
    return $linea.Substring($desde, $largo).Trim()
}

# Si winget instalo la app pero la version nueva recien se aplica al volver a abrirla. Por eso winget la
# sigue listando con la version vieja. Caso real del 05/12/2026: ChatGPT, "Successfully installed. Restart
# the application to complete the upgrade.", y el resumen decia que winget no compara bien sus versiones.
# Tambien el texto en espanol de winget ("Reinicie la aplicacion..."), con '.' en lugar de la tilde.
function Test-WingetPideReabrir($lineas) {
    return [bool](@($lineas) -match 'Restart the application|Reinici\w* la aplicaci.n')
}

# Resultado de un "winget upgrade" que fallo, en palabras: el texto de winget a veces es solo la ruta del
# log del instalador (con el nombre de usuario), que no explica nada y no debe ir al correo. Los codigos
# salen de "winget error <codigo>". Tipo 'NoAplica': winget nunca la va a poder actualizar (no es un fallo).
# Caso real del 27/11/2026 en otro equipo: 5 apps fallaron y 3 motivos eran rutas de log.
# -1978335107: la app esta instalada solo para el usuario y winget no la toca desde una consola de administrador
# (el script siempre lo es). Es 'NoAplica': fallaria igual en cada ejecucion. Caso real del 04/12/2026 en otro
# equipo: FFmpeg y uv, con el motivo en ingles.
function ConvertFrom-ResultadoWinget($codigo, $resultado, $id) {
    $abierta = 'suele pasar si la app estaba abierta'
    $motivo = switch ($codigo) {
        -1978335189 { 'la version nueva no aplica a este equipo (suele ser una version de pago o para otro sistema): se actualiza a mano' }
        -1978335107 {
            $comando = if ($id) { "winget upgrade --id $id" } else { 'winget upgrade' }
            "instalada solo para tu usuario: actualizala sin administrador con '$comando'"
        }
        -1978335226 { "fallo su instalador; $abierta" }
        -1978335159 { "fallo su instalador (MSI); $abierta" }
        -1978335184 {
            if ("$resultado" -match '\b1602\b') { "no se pudo quitar la version anterior (cancelado, codigo 1602); $abierta o su launcher" }
            else { "no se pudo quitar la version anterior; $abierta" }
        }
        -1978335146 { 'su instalador no funciona como administrador' }
        -1978334975 { 'la app estaba abierta' }
        -1978334974 { 'habia otra instalacion en curso' }
        -1978334973 { 'un archivo de la app estaba en uso' }
        -1978334971 { 'no hay espacio en el disco' }
        -1978334969 { 'sin conexion a internet' }
        default {
            if (-not "$resultado" -or "$resultado" -match '[A-Za-z]:\\') { 'fallo la instalacion (detalle en el log de winget)' }
            else { "$resultado" }
        }
    }
    $tipo = if ($codigo -in -1978335189, -1978335107) { 'NoAplica' } else { 'Fallo' }
    return [pscustomobject]@{ Tipo = $tipo; Motivo = "$motivo (codigo $codigo)" }
}

# Aplicaciones con actualizacion disponible segun winget, leidas de su tabla de texto.
# Las columnas se ubican por la posicion de los titulos (el idioma de winget no importa).
# Deja en $script:estadoWinget si la consulta funciono, para no decir "todo al dia" cuando
# en realidad winget fallo (sin internet, no instalado...):
#   'ok' (hay tabla), 'al dia' (winget confirma que no hay nada), 'no instalado' o 'error (codigo N)'
#
# Con $trabajo (de Start-ConsultaWinget) usa la lista que se consulto en segundo plano mientras corrian los
# pasos anteriores; si esa consulta fallo, o algun Id salio recortado con "..." (winget ajusta la tabla al
# ancho de la consola, y el trabajo no tiene ventana), la repite aqui.
function Get-AppsDesactualizadas($trabajo = $null) {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { $script:estadoWinget = 'no instalado'; return }
    if ($trabajo) {
        $r = Receive-TrabajoConLimite $trabajo 300
        $previa = @($r.Resultado)[0]
        if ($r.Ok -and $previa -and $null -ne $previa.Codigo) {
            $tabla = ConvertFrom-TablaWinget @($previa.Salida) $previa.Codigo
            if (-not @($tabla.Apps | Where-Object { $_.Id -match [char]0x2026 })) {
                Log "  lista consultada en segundo plano mientras corrian los pasos anteriores" DarkGray
                $script:estadoWinget = $tabla.Estado
                return $tabla.Apps
            }
            Log "  la lista en segundo plano salio recortada: se consulta de nuevo" DarkYellow
        } else {
            Log "  la consulta en segundo plano fallo ($(if ($r.Error) { $r.Error } else { 'sin resultado' })): se consulta de nuevo" DarkYellow
        }
    }
    $encAnterior = [Console]::OutputEncoding
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    try { $salida = winget upgrade --accept-source-agreements --disable-interactivity 2>$null }
    finally { [Console]::OutputEncoding = $encAnterior }
    $tabla = ConvertFrom-TablaWinget $salida $LASTEXITCODE
    $script:estadoWinget = $tabla.Estado
    $tabla.Apps
}

# Empieza "winget upgrade" (solo lista, no actualiza nada) en segundo plano: tarda 10-30 s esperando a la
# red, y asi esta listo al llegar al paso 16. $null si winget no esta o no se pudo iniciar.
function Start-ConsultaWinget {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $null }
    Start-Job -ErrorAction SilentlyContinue -ScriptBlock {
        try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
        $salida = winget upgrade --accept-source-agreements --disable-interactivity 2>$null
        [pscustomobject]@{ Salida = @($salida); Codigo = $LASTEXITCODE }
    }
}

# --- Versiones viejas de extensiones de VS Code (paso 4) ---
# Nombres de las carpetas marcadas en .obsolete ({"publisher.nombre-1.2.3":true,...}). Se lee con una
# expresion regular y no con ConvertFrom-Json (un JSON danado cortaria el paso). Solo nombres simples: nada
# con \ / o .. puede salir de la carpeta de extensiones.
function ConvertFrom-ObsoletoVsCode($texto) {
    @([regex]::Matches("$texto", '"([^"\\/:]+)"\s*:\s*true') | ForEach-Object { $_.Groups[1].Value } |
        Where-Object { $_ -notmatch '\.\.' -and $_ -notmatch '^\.' })
}

# Carpetas de extensiones viejas que todavia existen
function Get-ExtensionesObsoletas($carpeta) {
    $archivo = Join-Path $carpeta '.obsolete'
    if (-not (Test-Path -LiteralPath $archivo)) { return }
    ConvertFrom-ObsoletoVsCode (Get-Content -LiteralPath $archivo -Raw -ErrorAction SilentlyContinue) |
        ForEach-Object { Join-Path $carpeta $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Container }
}

# --- Navegadores de Playwright que ya no usa ningun proyecto (paso 6) ---
# Es lo mismo que hace Playwright al instalar otra version. Cada instalacion de Playwright deja en
# <cache>\.links un archivo con la ruta de su playwright-core, y su browsers.json dice que versiones usa.
# Las carpetas se llaman <nombre con _>-<revision>: chromium-1248, chromium_headless_shell-1248, ffmpeg-1013.

# Carpetas que usa una instalacion, a partir del texto de su browsers.json. $null si no se reconoce
# (entonces no se borra nada: no se sabria que necesita ese proyecto).
function ConvertFrom-BrowsersJson($texto) {
    $datos = $null
    try { $datos = "$texto" | ConvertFrom-Json } catch { return $null }
    if (-not $datos.browsers) { return $null }
    @($datos.browsers | ForEach-Object {
        $revision = if ($_.revisionOverrides -and $_.revisionOverrides.win64) { $_.revisionOverrides.win64 } else { $_.revision }
        "$($_.name -replace '-', '_')-$revision"
    })
}

# Carpetas de navegadores que ninguna instalacion existente usa. Las instalaciones cuya carpeta ya no
# existe (proyecto borrado) no cuentan, igual que en Playwright.
function Get-NavegadoresPlaywrightSinUso($carpeta) {
    if (-not (Test-Path -LiteralPath $carpeta)) { return }
    $enUso = @{}
    foreach ($link in Get-ChildItem -LiteralPath (Join-Path $carpeta '.links') -File -Force -ErrorAction SilentlyContinue) {
        $destino = "$(Get-Content -LiteralPath $link.FullName -Raw -ErrorAction SilentlyContinue)".Trim()
        if (-not $destino -or -not (Test-Path -LiteralPath $destino)) { continue }
        $usadas = ConvertFrom-BrowsersJson (Get-Content -LiteralPath (Join-Path $destino 'browsers.json') -Raw -ErrorAction SilentlyContinue)
        if ($null -eq $usadas) { Log "  Playwright: no se pudo leer que usa $destino; no se borra nada" DarkYellow; return }
        foreach ($u in $usadas) { $enUso[$u] = $true }
    }
    Get-ChildItem -LiteralPath $carpeta -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^[a-z_]+-\d+$' -and -not $enUso.ContainsKey($_.Name) } | ForEach-Object {
            [pscustomobject]@{ Nombre = $_.Name; Ruta = $_.FullName; Bytes = [double](Get-FolderSize $_.FullName) }
        }
}

# --- node_modules de proyectos sin tocar (paso 6, solo informa) ---
# Si algo dentro de la carpeta del proyecto (sin contar node_modules ni .git) cambio despues de $limite.
# Baja hasta $profundidad niveles: alcanza para src\, y no recorre proyectos enormes.
function Test-ProyectoReciente($carpeta, $limite, $profundidad = 3) {
    foreach ($item in Get-ChildItem -LiteralPath $carpeta -Force -ErrorAction SilentlyContinue) {
        if ($item.PSIsContainer) {
            if ($item.Name -in 'node_modules', '.git' -or $profundidad -le 0) { continue }
            if (Test-ProyectoReciente $item.FullName $limite ($profundidad - 1)) { return $true }
        } elseif ($item.LastWriteTime -gt $limite) { return $true }
    }
    return $false
}

# Busca carpetas node_modules dentro de $raiz (hasta $profundidad niveles) cuyo proyecto no cambio en $dias
# dias. No entra en node_modules, .git, AppData ni carpetas ocultas o enlazadas. Con $segundosMax como tope
# (buscar y medir): si se pasa, devuelve lo encontrado hasta ahi con Incompleto.
function Find-NodeModulesViejos($raiz, $dias = 90, $profundidad = 5, $segundosMax = 90) {
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $limite = (Get-Date).AddDays(-$dias)
    $encontrados = New-Object Collections.Generic.List[object]
    $pendientes = New-Object Collections.Generic.Queue[object]
    $pendientes.Enqueue(@($raiz, 0))
    $incompleto = $false
    while ($pendientes.Count -gt 0) {
        if ($reloj.Elapsed.TotalSeconds -gt $segundosMax) { $incompleto = $true; break }
        $carpeta, $nivel = $pendientes.Dequeue()
        foreach ($sub in Get-ChildItem -LiteralPath $carpeta -Directory -Force -ErrorAction SilentlyContinue) {
            if ($sub.Name -eq 'node_modules') {
                if (-not (Test-ProyectoReciente $carpeta $limite)) { $encontrados.Add([pscustomobject]@{ Proyecto = $carpeta; Ruta = $sub.FullName; Bytes = $null }) }
                continue
            }
            $oculta = [int]($sub.Attributes -band ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::ReparsePoint)) -ne 0
            if ($oculta -or $sub.Name -like '.*' -or $sub.Name -in 'AppData', 'node_modules' -or $nivel + 1 -gt $profundidad) { continue }
            $pendientes.Enqueue(@($sub.FullName, ($nivel + 1)))
        }
    }
    foreach ($e in $encontrados) {
        if ($reloj.Elapsed.TotalSeconds -gt $segundosMax) { $incompleto = $true; break }
        $e.Bytes = [double](Get-FolderSize $e.Ruta)
    }
    [pscustomobject]@{
        Proyectos  = @($encontrados | Where-Object { $null -ne $_.Bytes } | Sort-Object Bytes -Descending)
        Incompleto = $incompleto
    }
}

# --- Papelera de reciclaje (paso 1) ---
# Cada elemento son dos archivos en <unidad>:\$Recycle.Bin\<SID del usuario>: $R... es lo borrado y
# $I... su ficha (tamano, fecha en que se borro y ruta original). Se lee la fecha de la ficha porque la del
# archivo es la de su ultima modificacion, no la del borrado.

# Lee una ficha $I (bytes). Version 1 (Vista a 8.1): ruta fija de 260 caracteres desde el byte 24.
# Version 2 (Windows 10+): largo de la ruta en el byte 24 y la ruta desde el 28. $null si no se reconoce.
function ConvertFrom-FichaPapelera($bytes) {
    if (-not $bytes -or $bytes.Length -lt 28) { return $null }
    $version = [BitConverter]::ToInt64($bytes, 0)
    $horaArchivo = [BitConverter]::ToInt64($bytes, 16)
    # 2650467743999999999 = 31/12/9999, la ultima fecha que acepta FromFileTimeUtc
    if ($horaArchivo -le 0 -or $horaArchivo -gt 2650467743999999999) { return $null }
    $ruta = switch ($version) {
        1 { [Text.Encoding]::Unicode.GetString($bytes, 24, [math]::Min(520, $bytes.Length - 24)) }
        2 {
            $largo = [BitConverter]::ToInt32($bytes, 24)
            [Text.Encoding]::Unicode.GetString($bytes, 28, [math]::Max(0, [math]::Min(2 * $largo, $bytes.Length - 28)))
        }
        default { return $null }
    }
    [pscustomobject]@{
        Bytes = [BitConverter]::ToInt64($bytes, 8)
        Fecha = [DateTime]::FromFileTimeUtc($horaArchivo).ToLocalTime()
        Ruta  = $ruta.Split([char]0)[0]
    }
}

# Carpetas de la papelera del usuario actual, una por unidad fija. Solo las suyas: la papelera de otra
# cuenta del equipo es de esa persona.
function Get-CarpetasPapelera {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and "$($_.DriveType)" -eq 'Fixed' } |
        ForEach-Object { "$($_.DriveLetter):\`$Recycle.Bin\$sid" } | Where-Object { Test-Path -LiteralPath $_ }
}

# Elementos de esas carpetas que se borraron hace mas de $dias dias, del mas grande al mas chico
function Get-PapeleraVieja($carpetas, $dias) {
    $limite = (Get-Date).AddDays(-$dias)
    @(foreach ($carpeta in $carpetas) {
        foreach ($ficha in Get-ChildItem -LiteralPath $carpeta -Force -File -Filter '$I*' -ErrorAction SilentlyContinue) {
            $info = ConvertFrom-FichaPapelera (Get-Content -LiteralPath $ficha.FullName -Encoding Byte -ReadCount 0 -ErrorAction SilentlyContinue)
            if (-not $info -or $info.Fecha -gt $limite) { continue }
            $contenido = Join-Path $carpeta ('$R' + $ficha.Name.Substring(2))
            # Ficha sin contenido (el Explorador no la muestra): cuenta 0, no el tamano original que dice la
            # ficha. Pasaba en este equipo el 27/11/2026: 3 de 4 fichas eran de cosas que ya no estaban.
            $existe = Test-Path -LiteralPath $contenido
            [pscustomobject]@{
                Nombre    = Split-Path $info.Ruta -Leaf
                Fecha     = $info.Fecha
                Bytes     = if ($existe) { [double][math]::Max(0, $info.Bytes) } else { [double]0 }
                Ficha     = $ficha.FullName
                Contenido = $contenido
                SinContenido = -not $existe
            }
        }
    }) | Sort-Object Bytes -Descending
}

# Borra esos elementos (lo borrado y su ficha) y devuelve los MB liberados, medidos en el disco
function Remove-ElementosPapelera($elementos) {
    $liberado = 0; $borrados = 0; $omitidos = 0
    foreach ($e in $elementos) {
        $bytes = 0
        if (Test-Path -LiteralPath $e.Contenido) {
            $item = Get-Item -LiteralPath $e.Contenido -Force
            $bytes = if ($item.PSIsContainer) { [double](Get-FolderSize $item.FullName) } else { [double]$item.Length }
            Remove-Item -LiteralPath $e.Contenido -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable err
            if ($err) { Log "  en uso, omitido: $($e.Nombre)" DarkYellow; $omitidos++; continue }
        }
        # Sin su ficha, Windows deja de mostrarlo en la papelera
        Remove-Item -LiteralPath $e.Ficha -Force -ErrorAction SilentlyContinue
        Log "  borrado: $($e.Nombre) (de la papelera)" DarkGray
        $liberado += $bytes
        $borrados++
    }
    $mb = [math]::Round($liberado / 1MB, 2)
    Log "  papelera: $borrados borrados, $omitidos omitidos, $(Format-Tamano $liberado -Detalle) liberados" Green
    return $mb
}

# Lee la salida de "winget upgrade" (lineas de texto) y su codigo de salida. Devuelve Estado
# ('ok', 'al dia' o 'error (codigo N)') y Apps (Nombre, Id, Instalada, Disponible).
# Separada de la llamada a winget para poder probarla con salidas reales guardadas (tests\).
function ConvertFrom-TablaWinget($salida, $codigo) {
    # Quitar la animacion de carga que winget escribe con `r antes de la tabla
    $lineas = @($salida | ForEach-Object { ("$_" -split "`r")[-1] })
    $iSep = 0..($lineas.Count - 1) | Where-Object { $lineas[$_] -match '^-{10,}$' } | Select-Object -First 1
    $col = if ($null -ne $iSep -and $iSep -ge 1) {
        @([regex]::Matches($lineas[$iSep - 1], '\S+') | ForEach-Object { $_.Index })   # Nombre, Id, Version, Disponible, Origen
    }
    if (-not $col -or $col.Count -lt 5) {
        # Sin tabla: 0 o "No installed package found" (-1978335212) = no hay actualizaciones; otro codigo = fallo
        $estado = if ($codigo -eq 0 -or $codigo -eq -1978335212) { 'al dia' } else { "error (codigo $codigo)" }
        return [pscustomobject]@{ Estado = $estado; Apps = @() }
    }
    $apps = @(foreach ($l in $lineas[($iSep + 1)..($lineas.Count - 1)]) {
        # La tabla termina en la primera linea vacia o en el total ("17 upgrades available.",
        # 3 palabras; una fila de app tiene al menos 5 columnas aunque el nombre empiece con numero)
        if (-not $l.Trim() -or ($l -match '^\d+ ' -and @($l.Trim() -split '\s+').Count -le 4)) { break }
        $app = [pscustomobject]@{
            Nombre     = Get-Columna $l 0 $col[1]
            Id         = Get-Columna $l $col[1] $col[2]
            Instalada  = Get-Columna $l $col[2] $col[3]
            Disponible = Get-Columna $l $col[3] $col[4]
        }
        if ($app.Id) { $app }
    })
    return [pscustomobject]@{ Estado = 'ok'; Apps = $apps }
}

$total = 0
$compactados = @()
$trimError = $null   # motivo si el TRIM del paso 14 falla (va al resumen)
$dockerLiberado = 0          # bytes liberados dentro del disco virtual de Docker (paso 11)
$imagenesDockerBorradas = @()
$actualizacionesWsl = @()    # resultado de apt por distribucion WSL (paso 12)
$resultadoSfc = $null        # paso 10 (ConvertFrom-ResultadoSfc); $null si no se hizo o no se reconocio
$libreInicio = (Get-PSDrive C).Free
$puntosInicio = Get-EspacioPuntos   # para explicar en el resumen si el espacio libre baja
# Los puntos que habia al empezar: el paso 15 dice cuales quito Windows solo durante la limpieza
$listaPuntosInicio = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber)
$inicioLimpieza = Get-Date          # paso 15: instantaneas que Windows borro solo desde aqui
$maxPuntos = 2         # puntos de restauracion a conservar (se borran los mas viejos)
$horasTemporales = 24  # en los pasos 1 y 2 solo se borran temporales sin modificar en este tiempo
$diasVolcados = 7      # paso 7: si hubo un pantallazo azul en estos dias, se conservan los volcados de memoria
$diasRestosActualizacion = 10  # paso 9: restos de una actualizacion grande solo se ofrecen borrar pasado este tiempo
$diasPapelera = 30     # paso 1: de la papelera solo se ofrece borrar lo que lleva ahi mas de este tiempo
$diasNodeModules = 90  # paso 6: se informan los node_modules de proyectos sin cambios en este tiempo (no se borran)

$navegadores = @(
    @{ Nombre = 'Chrome';  Proceso = 'chrome';  Datos = "$env:LOCALAPPDATA\Google\Chrome\User Data" },
    @{ Nombre = 'Edge';    Proceso = 'msedge';  Datos = "$env:LOCALAPPDATA\Microsoft\Edge\User Data" },
    @{ Nombre = 'Brave';   Proceso = 'brave';   Datos = "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data" },
    @{ Nombre = 'Firefox'; Proceso = 'firefox'; Datos = "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles" }
) | Where-Object { Test-Path $_.Datos }

# Apps de chat hechas con Electron/WebView2: guardan cache igual que Chrome (se limpia en el paso 4)
$appsChat = @(
    @{ Nombre = 'Teams';           Proceso = 'ms-teams'; Datos = "$env:LOCALAPPDATA\Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams" },
    @{ Nombre = 'Teams (clasico)'; Proceso = 'Teams';    Datos = "$env:APPDATA\Microsoft\Teams" },
    @{ Nombre = 'Discord';         Proceso = 'Discord';  Datos = "$env:APPDATA\discord" },
    @{ Nombre = 'Slack';           Proceso = 'slack';    Datos = "$env:APPDATA\Slack" }
) | Where-Object { Test-Path $_.Datos }

# ======================================================================
# Inicio: encabezado y preguntas (todas al principio, para que despues corra sola)
# ======================================================================
Write-CajaConsola 'LIMPIEZA DE WINDOWS'
Write-Host "  $env:COMPUTERNAME - $(Get-Date -Format 'dd/MM/yyyy HH:mm') - como administrador" -ForegroundColor DarkGray
if ($null -ne $modoConsola) {
    Log "Seleccion con el mouse desactivada hasta el final (un clic en la ventana ya no detiene la limpieza)" DarkGray
} else {
    Log "No se pudo desactivar la seleccion con el mouse: no hagas clic en la ventana; si su titulo dice 'Seleccionar', presiona Esc" DarkYellow
}
# Mientras se reunen los datos de las preguntas la ventana no muestra nada mas: se avisa que va a tardar
Log "Revisando el equipo para las preguntas (WSL, Docker, papelera...); puede tardar un poco" DarkGray

# Datos que necesitan las preguntas
$discosVirtuales = @(Get-DiscosVirtuales)
$dockerInstalado = [bool](Get-Command docker -ErrorAction SilentlyContinue)
$dockerActivo = Test-DockerActivo
$imagenesDockerSinUso = if ($dockerActivo) { @(Get-ImagenesDockerSinUso) } else { @() }
$listaImagenes = ($imagenesDockerSinUso.Nombre -join ', ')
# Distribuciones WSL con apt (consultarlas arranca cada distro unos segundos)
$distrosApt = @(Get-DistrosApt)
# Cache de NuGet (.NET): paquetes descargados (respeta NUGET_PACKAGES si se cambio la carpeta) y cache HTTP
$carpetaPaquetesNuget = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { "$HOME\.nuget\packages" }
$carpetasNuget = @($carpetaPaquetesNuget, "$env:LOCALAPPDATA\NuGet\v3-cache", "$env:LOCALAPPDATA\NuGet\plugins-cache") |
    Where-Object { Test-Path $_ }
$bytesNuget = ($carpetasNuget | ForEach-Object { Get-FolderSize $_ } | Measure-Object -Sum).Sum
# Logs de las apps de PM2 (Node.js): respeta PM2_HOME si se cambio la carpeta
$carpetaPm2 = if ($env:PM2_HOME) { $env:PM2_HOME } else { "$HOME\.pm2" }
$carpetaLogsPm2 = Join-Path $carpetaPm2 'logs'
$bytesLogsPm2 = if (Test-Path $carpetaLogsPm2) { [double](Get-FolderSize $carpetaLogsPm2) } else { 0 }
# Cache de las apps de chat: si una esta abierta, solo se pregunta si vale la pena cerrarla
foreach ($app in $appsChat) {
    $app.Carpetas = @(Get-CarpetasCache $app.Datos)
    $app.Bytes = [double](($app.Carpetas | ForEach-Object { Get-FolderSize $_ } | Measure-Object -Sum).Sum)
}
$restosActualizacion = @(Get-RestosActualizacion)
# Papelera: lo que lleva ahi mas de $diasPapelera dias (lo mismo que borra el Sensor de almacenamiento de Windows)
$papeleraVieja = @(Get-PapeleraVieja @(Get-CarpetasPapelera) $diasPapelera)
# Fichas sin su archivo: el Explorador no las muestra, y quitarlas no libera ni pierde nada. Se quitan sin
# preguntar en el paso 1; si no, salian en cada log sin llegar nunca a la pregunta (27/11/2026: 3 de 0 MB)
$papeleraHuerfana = @($papeleraVieja | Where-Object SinContenido)
$papeleraVieja = @($papeleraVieja | Where-Object { -not $_.SinContenido })
$bytesPapelera = [double]($papeleraVieja | Measure-Object Bytes -Sum).Sum
# Navegadores de Playwright que ya no usa ningun proyecto (respeta PLAYWRIGHT_BROWSERS_PATH si se cambio)
$carpetaPlaywright = if ($env:PLAYWRIGHT_BROWSERS_PATH -and $env:PLAYWRIGHT_BROWSERS_PATH -ne '0') { $env:PLAYWRIGHT_BROWSERS_PATH } else { "$env:LOCALAPPDATA\ms-playwright" }
$navegadoresPlaywright = @(Get-NavegadoresPlaywrightSinUso $carpetaPlaywright)
$bytesPlaywright = [double]($navegadoresPlaywright | Measure-Object Bytes -Sum).Sum

# Solo se pregunta lo que aplica en este equipo y en este momento
$preguntas = New-Object System.Collections.ArrayList
if ($bytesPapelera -gt 50MB) {
    # Son archivos que el usuario borro, no cache: se muestra que hay y se pregunta siempre
    $detalle = @("$($papeleraVieja.Count) elemento(s) que borraste hace mas de $diasPapelera dias; ocupan $(Format-Tamano $bytesPapelera). Lo mas reciente se conserva.")
    $detalle += 'Los mas grandes:'
    $detalle += $papeleraVieja | Select-Object -First 5 | ForEach-Object { "  - $($_.Nombre) ($(Format-Tamano $_.Bytes), borrado el $($_.Fecha.ToString('dd/MM/yyyy')))" }
    if ($papeleraVieja.Count -gt 5) { $detalle += "  y $($papeleraVieja.Count - 5) mas." }
    $detalle += 'Despues ya no se pueden recuperar.'
    [void]$preguntas.Add(@{ Clave = 'papelera'; Titulo = 'Vaciar lo viejo de la papelera de reciclaje'; Detalle = $detalle })
}
foreach ($nav in $navegadores) {
    if (Get-Process $nav.Proceso -ErrorAction SilentlyContinue) {
        [void]$preguntas.Add(@{ Clave = "nav:$($nav.Nombre)"; Titulo = "Cerrar $($nav.Nombre) para limpiar su cache"
            Detalle = @("$($nav.Nombre) esta abierto: se cerraran todas sus ventanas.", 'Si dices que no, se salta su cache.') })
    }
}
foreach ($app in $appsChat) {
    if ($app.Bytes -gt 50MB -and (Get-Process $app.Proceso -ErrorAction SilentlyContinue)) {
        [void]$preguntas.Add(@{ Clave = "app:$($app.Nombre)"; Titulo = "Cerrar $($app.Nombre) para limpiar su cache"
            Detalle = @("$($app.Nombre) esta abierto y su cache ocupa $(Format-Tamano $app.Bytes). Se cerrara y no se vuelve a abrir solo.",
                'Si estas en una llamada, responde N.') })
    }
}
if ($bytesNuget -gt 50MB) {
    # Con poco tamano no vale la pena preguntar
    [void]$preguntas.Add(@{ Clave = 'nuget'; Titulo = 'Borrar la cache de paquetes NuGet (.NET)'
        Detalle = @("Ocupa $(Format-Tamano $bytesNuget). La proxima compilacion de un proyecto .NET tendra que volver a descargar sus paquetes.") })
}
if ($bytesPlaywright -gt 50MB) {
    # Se vuelven a descargar con "npx playwright install" si un proyecto los necesita: se pregunta igual
    $detalle = @('Navegadores de prueba que ya no usa ningun proyecto con Playwright:')
    $detalle += $navegadoresPlaywright | ForEach-Object { "  - $($_.Nombre) ($(Format-Tamano $_.Bytes))" }
    $detalle += 'Si un proyecto los vuelve a necesitar, se descargan con: npx playwright install'
    [void]$preguntas.Add(@{ Clave = 'playwright'; Titulo = 'Borrar navegadores de Playwright sin usar'; Detalle = $detalle })
}
if ($bytesLogsPm2 -gt 50MB) {
    [void]$preguntas.Add(@{ Clave = 'pm2'; Titulo = 'Vaciar los logs de PM2 (Node.js)'
        Detalle = @("Ocupan $(Format-Tamano $bytesLogsPm2). Se pierde el historial de salida y errores de las apps; las apps siguen corriendo.") })
}
[void]$preguntas.Add(@{ Clave = 'dism'; Titulo = 'Limpieza profunda de Windows (DISM)'
    Detalle = @('Borra versiones viejas de componentes de Windows Update. Tarda 5-15 minutos.',
        'Despues no se podra desinstalar las actualizaciones ya instaladas.') })
# Restos de una actualizacion grande: solo si ninguno es reciente (actualizacion en curso o que aun se puede deshacer)
$bytesRestos = ($restosActualizacion | Measure-Object Bytes -Sum).Sum
if ($bytesRestos -gt 100MB -and -not ($restosActualizacion | Where-Object Reciente)) {
    $detalle = @('Archivos de la version anterior de Windows y de su instalador:')
    $detalle += $restosActualizacion | ForEach-Object { "  - C:\$($_.Nombre) ($(Format-Tamano $_.Bytes))" }
    $detalle += 'Despues ya no se podra volver a la version anterior de Windows. Los borra el Liberador de espacio de Windows.'
    [void]$preguntas.Add(@{ Clave = 'restos'; Titulo = 'Borrar los restos de la ultima actualizacion grande de Windows'; Detalle = $detalle })
}
[void]$preguntas.Add(@{ Clave = 'reparacion'; Titulo = 'Revisar y reparar archivos de Windows (SFC + DISM)'
    Detalle = @('Crea un punto de restauracion antes. Tarda 10-60 minutos; en un disco lento, varias horas.') })
if ($imagenesDockerSinUso) {
    # Se muestra exactamente que se borraria; despues se borran solo esas (por nombre)
    $bytesImagenes = ($imagenesDockerSinUso | Sort-Object Id -Unique | Measure-Object Bytes -Sum).Sum
    $detalle = @('Imagenes que no usa ningun contenedor:')
    $detalle += $imagenesDockerSinUso | ForEach-Object { "  - $($_.Nombre) ($(Format-Tamano $_.Bytes))" }
    $detalle += 'Total: hasta {0:N2} GB. Si se vuelven a necesitar hay que descargarlas o reconstruirlas.' -f ($bytesImagenes / 1GB)
    [void]$preguntas.Add(@{ Clave = 'imagenes'; Titulo = 'Borrar imagenes de Docker sin usar'; Detalle = $detalle })
}
if ($distrosApt) {
    [void]$preguntas.Add(@{ Clave = 'wsl'; Titulo = 'Actualizar los paquetes de Linux en WSL (apt)'
        Detalle = @("Distribuciones: $($distrosApt -join ', '). Necesita internet.",
            'Solo actualiza lo que ya esta instalado: no instala ni quita paquetes y conserva tu configuracion.') })
}
if ($discosVirtuales) {
    [void]$preguntas.Add(@{ Clave = 'compactar'; Titulo = 'Compactar los discos virtuales de Docker y WSL'
        Detalle = @('Se apagan Docker y WSL mientras tanto (los contenedores en marcha se detienen).') })
}
[void]$preguntas.Add(@{ Clave = 'actualizar'; Titulo = 'Actualizar las aplicaciones desactualizadas (winget)'
    Detalle = @('Algunas apps pueden cerrarse mientras se actualizan.') })

# Interpreta una respuesta: 'S', 'N', 'T' (si a esta y a todas las que faltan) o $null (no valida).
# Enter sin escribir nada no es valido: hay que elegir (lo pidio el usuario el 2026-11-26).
# $null (Read-Host sin entrada, por ejemplo con la entrada cerrada) = N, para no preguntar para siempre.
function ConvertFrom-RespuestaSiNo($texto) {
    if ($null -eq $texto) { return 'N' }
    $resp = "$texto".Trim()
    if ($resp -match '^(s|si)$') { return 'S' }
    if ($resp -match '^(n|no)$') { return 'N' }
    if ($resp -match '^(t|todas?|todo)$') { return 'T' }
    return $null
}

# Tarjeta de una pregunta S/N/T. Otra respuesta (o Enter sin nada) se vuelve a preguntar.
# Con -SiATodas la tarjeta se muestra igual (para que quede a la vista y en el log), pero sin preguntar.
# La respuesta se repite en su propia linea porque lo que se escribe en Read-Host no queda en el log.
function Read-SiNo($pregunta, $numero, $cantidad, [switch]$SiATodas) {
    Write-Host ''
    Write-Host ('  [{0}/{1}] {2}' -f $numero, $cantidad, $pregunta.Titulo) -ForegroundColor White
    foreach ($linea in $pregunta.Detalle) { Write-Host "        $linea" -ForegroundColor DarkGray }
    if ($SiATodas) { Write-Host '        -> SI (todas)' -ForegroundColor Green; return 'S' }
    $opciones = if ($cantidad -gt 1) { '        S/N, T = si a todas' } else { '        S/N' }
    while ($true) {
        $resp = ConvertFrom-RespuestaSiNo (Read-Host $opciones)
        if ($resp -eq 'S') { Write-Host '        -> SI' -ForegroundColor Green; return 'S' }
        if ($resp -eq 'T') { Write-Host '        -> SI (y a todas las que faltan)' -ForegroundColor Green; return 'T' }
        if ($resp -eq 'N') { Write-Host '        -> NO' -ForegroundColor DarkGray; return 'N' }
        Write-Host '        Respuesta no valida: escribe S, N o T' -ForegroundColor Yellow
    }
}

$respuestas = @{}
if ($preguntas.Count -gt 0) {
    Write-SeccionConsola 'ANTES DE EMPEZAR'
    Write-Host "  $($preguntas.Count) pregunta(s). Despues la limpieza sigue sola, sin pedir nada mas." -ForegroundColor Gray
    $siATodas = $false
    for ($i = 0; $i -lt $preguntas.Count; $i++) {
        $resp = Read-SiNo $preguntas[$i] ($i + 1) $preguntas.Count -SiATodas:$siATodas
        if ($resp -eq 'T') { $siATodas = $true }
        $respuestas[$preguntas[$i].Clave] = ($resp -ne 'N')
    }
}
$cerrarNav = @{}
foreach ($nav in $navegadores) {
    if ($respuestas.ContainsKey("nav:$($nav.Nombre)")) { $cerrarNav[$nav.Nombre] = $respuestas["nav:$($nav.Nombre)"] }
}
$cerrarApp = @{}
foreach ($app in $appsChat) { $cerrarApp[$app.Nombre] = [bool]$respuestas["app:$($app.Nombre)"] }
$borrarRestos         = [bool]$respuestas['restos']
$hacerDism            = [bool]$respuestas['dism']
$hacerReparacion      = [bool]$respuestas['reparacion']
$borrarImagenesDocker = [bool]$respuestas['imagenes']
$actualizarWsl        = [bool]$respuestas['wsl']
$hacerCompactar       = [bool]$respuestas['compactar']
$hacerActualizar      = [bool]$respuestas['actualizar']
$borrarNuget          = [bool]$respuestas['nuget']
$borrarLogsPm2        = [bool]$respuestas['pm2']
$borrarPapelera       = [bool]$respuestas['papelera']
$borrarPlaywright     = [bool]$respuestas['playwright']

Write-SeccionConsola 'LIMPIEZA EN CURSO'
Log "Todo listo: puedes dejar la ventana y volver cuando aparezca el resumen." Cyan
# Si una ejecucion anterior se corto en medio del Liberador de espacio (paso 9), su perfil temporal quedo puesto
$marcasViejas = @(Remove-PerfilLiberador)
if ($marcasViejas) {
    Log "Se quito el perfil temporal del Liberador de espacio que dejo una ejecucion anterior cortada ($($marcasViejas -join ', '))" DarkYellow
}
# La lista de winget (paso 16) solo espera a la red: se consulta en segundo plano desde ya
$trabajoWinget = Start-ConsultaWinget

# --- Paso 1: archivos temporales del usuario y lo viejo de la papelera ---
Start-Paso 1 "Paso 1: temporales del usuario ($env:TEMP), los de mas de $horasTemporales h, y papelera de reciclaje"
$total += Clear-Folder $env:TEMP -HorasMinimas $horasTemporales
if ($papeleraHuerfana) {
    Log "  papelera: $($papeleraHuerfana.Count) ficha(s) sin su archivo (el Explorador no las muestra; no libera ni pierde nada)"
    Remove-ElementosPapelera $papeleraHuerfana | Out-Null
}
if ($borrarPapelera) {
    Log "  papelera: lo borrado hace mas de $diasPapelera dias..."
    $total += Remove-ElementosPapelera $papeleraVieja
} elseif ($papeleraVieja) {
    $porque = if ($bytesPapelera -gt 50MB) { 'respondiste N' } else { 'ocupa 50 MB o menos' }
    Log "  papelera conservada: $($papeleraVieja.Count) elemento(s) de hace mas de $diasPapelera dias, $(Format-Tamano $bytesPapelera) ($porque)" DarkGray
} else {
    Log "  papelera: nada de hace mas de $diasPapelera dias" DarkGray
}

# --- Paso 2: temporales de Windows ---
$winTemp = Join-Path $env:SystemRoot 'Temp'
Start-Paso 2 "Paso 2: temporales de Windows ($winTemp), los de mas de $horasTemporales h"
$total += Clear-Folder $winTemp -HorasMinimas $horasTemporales

# --- Paso 3: cache de descargas de Windows Update ---
# Hay que detener los servicios para que suelten los archivos
$wuCache = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
Start-Paso 3 "Paso 3: cache de Windows Update ($wuCache)"
$servicios = 'wuauserv', 'bits'
foreach ($s in $servicios) {
    Log "  deteniendo servicio $s..."
    # Igual que al iniciar (abajo): sin -WarningAction escribe "WARNING: Waiting for service ... to stop..."
    # cada 2 s mientras wuauserv termina lo que estaba haciendo (5 lineas en el log del 30/11/2026).
    Stop-Service $s -Force -ErrorAction SilentlyContinue -WarningAction SilentlyContinue
    $estado = (Get-Service $s -ErrorAction SilentlyContinue).Status
    if ($estado -and "$estado" -ne 'Stopped') {
        Log "  servicio $s quedo en estado '$estado': puede que parte de su cache siga en uso" DarkYellow
    }
}
$total += Clear-Folder $wuCache
foreach ($s in $servicios) {
    # Sin -WarningAction, PowerShell escribe "ADVERTENCIA: Esperando a que se inicie el servicio..."
    # cada pocos segundos mientras arranca (BITS suele tardar): asusta y no dice si al final arranco.
    # En su lugar se registra el estado final.
    Start-Service $s -ErrorAction SilentlyContinue -ErrorVariable errServicio -WarningAction SilentlyContinue
    $estado = (Get-Service $s -ErrorAction SilentlyContinue).Status
    if ("$estado" -eq 'Running') { Log "  servicio $s en marcha de nuevo" }
    else {
        # No es grave: Windows lo vuelve a iniciar solo cuando lo necesita
        Log "  servicio $s quedo en estado '$estado' (Windows lo inicia solo cuando lo necesita)" DarkYellow
    }
}

# --- Paso 4: cache de navegadores y VS Code ---
# Solo cache (no toca historial, cookies, contrasenas ni sesiones)
Start-Paso 4 "Paso 4: cache de navegadores, VS Code y apps de chat"
foreach ($nav in $navegadores) {
    # Con el navegador abierto la cache esta bloqueada: solo se cierra si se autorizo al inicio
    if (Get-Process $nav.Proceso -ErrorAction SilentlyContinue) {
        if (-not $cerrarNav[$nav.Nombre]) {
            # Sin permiso, o se abrio despues de las preguntas
            Log "  $($nav.Nombre) esta abierto y no se autorizo cerrarlo: omitido" DarkYellow
            continue
        }
        Stop-Programa $nav.Proceso $nav.Nombre
    }

    if ($nav.Proceso -eq 'firefox') {
        $carpetas = Get-ChildItem $nav.Datos -Directory | ForEach-Object { Join-Path $_.FullName 'cache2' }
    } else {
        # Navegadores basados en Chromium: un perfil por carpeta (Default, Profile 1, ...)
        $perfiles = Get-ChildItem $nav.Datos -Directory | Where-Object { $_.Name -match '^(Default|Profile \d+)$' }
        $carpetas = foreach ($p in $perfiles) {
            foreach ($c in 'Cache', 'Code Cache', 'GPUCache') { Join-Path $p.FullName $c }
        }
    }
    foreach ($c in $carpetas | Where-Object { Test-Path $_ }) {
        Log "  $($nav.Nombre): $c"
        $total += Clear-Folder $c
    }
}

# VS Code usa el mismo motor que Chrome y guarda caches parecidas. No se ofrece cerrarlo
# (podria haber archivos sin guardar): si esta abierto, simplemente se salta.
$carpetaVSCode = "$env:APPDATA\Code"
if (Test-Path $carpetaVSCode) {
    if (Get-Process 'Code' -ErrorAction SilentlyContinue) {
        Log "  VS Code esta abierto: su cache se salta (cierralo antes de la limpieza para incluirla)" DarkYellow
    } else {
        foreach ($c in 'Cache', 'CachedData', 'Code Cache', 'GPUCache', 'CachedExtensionVSIXs') {
            $ruta = Join-Path $carpetaVSCode $c
            if (Test-Path $ruta) {
                Log "  VS Code: $ruta"
                $total += Clear-Folder $ruta
            }
        }
    }
}
# Versiones viejas de extensiones de VS Code: al actualizar una extension, VS Code anota la carpeta vieja en
# .obsolete y la borra al volver a abrirse; si no se cierra en dias, quedan ahi. Solo esas y con VS Code cerrado.
$carpetaExtensiones = if ($env:VSCODE_EXTENSIONS) { $env:VSCODE_EXTENSIONS } else { "$HOME\.vscode\extensions" }
$extensionesViejas = @(Get-ExtensionesObsoletas $carpetaExtensiones)
if ($extensionesViejas -and -not (Get-Process 'Code' -ErrorAction SilentlyContinue)) {
    $antes = [double](($extensionesViejas | ForEach-Object { Get-FolderSize $_ } | Measure-Object -Sum).Sum)
    foreach ($e in $extensionesViejas) {
        Remove-Item -LiteralPath $e -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable err
        if ($err) { Log "  en uso, omitido: $(Split-Path $e -Leaf)" DarkYellow } else { Log "  borrado: $(Split-Path $e -Leaf) (version vieja de una extension de VS Code)" DarkGray }
    }
    $despues = [double](($extensionesViejas | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-FolderSize $_ } | Measure-Object -Sum).Sum)
    $liberado = [math]::Round([math]::Max([double]0, $antes - $despues) / 1MB, 2)
    Log "  extensiones viejas de VS Code: $(Format-Tamano ($liberado * 1MB) -Detalle) liberados" Green
    $total += $liberado
} elseif ($extensionesViejas) {
    Log "  extensiones viejas de VS Code conservadas: VS Code esta abierto (las borra el mismo al reiniciarse)" DarkGray
}

# Apps de chat (Teams, Discord, Slack): solo su cache de tipo Chrome. Si estan abiertas se saltan,
# salvo que se haya autorizado cerrarlas (solo se pregunta cuando la cache pasa de 50 MB)
foreach ($app in $appsChat | Where-Object { $_.Carpetas }) {
    if (Get-Process $app.Proceso -ErrorAction SilentlyContinue) {
        if (-not $cerrarApp[$app.Nombre]) {
            Log "  $($app.Nombre) esta abierto: su cache ($(Format-Tamano $app.Bytes)) se salta" DarkYellow
            continue
        }
        Stop-Programa $app.Proceso $app.Nombre
    }
    foreach ($c in $app.Carpetas | Where-Object { Test-Path $_ }) {
        Log "  $($app.Nombre): $c"
        $total += Clear-Folder $c
    }
}

# Limpia una lista de carpetas, saltando las que no existen
function Clear-Folders($carpetas) {
    $liberado = 0
    foreach ($c in $carpetas | Where-Object { Test-Path $_ }) {
        Log "  $c"
        $liberado += Clear-Folder $c
    }
    return $liberado
}

# --- Paso 5: cache de shaders de la GPU (se regenera sola) ---
Start-Paso 5 "Paso 5: cache de shaders de la GPU"
$total += Clear-Folders @(
    "$env:LOCALAPPDATA\NVIDIA\DXCache",
    "$env:LOCALAPPDATA\NVIDIA\GLCache",
    "$env:LOCALAPPDATA\D3DSCache",
    "$env:LOCALAPPDATA\AMD\DxCache"
)

# --- Paso 6: cache de paquetes de desarrollo (pip, npm y, si se autorizo, NuGet y logs de PM2) ---
Start-Paso 6 "Paso 6: cache de paquetes de desarrollo (pip, npm, Yarn, pnpm, Go, Composer, uv, Bun, conda, Playwright, NuGet) y logs de PM2"
# Yarn 1: los proyectos tienen su propia copia en node_modules. La cache de Yarn 2+ (Berry) no se toca:
# con Plug'n'Play los proyectos leen los paquetes directamente de ahi y dejarian de funcionar hasta reinstalar.
$total += Clear-Folders @(
    "$env:LOCALAPPDATA\pip\Cache",
    "$env:LOCALAPPDATA\npm-cache",
    "$env:LOCALAPPDATA\Yarn\Cache"
)
# pnpm: los node_modules de los proyectos son enlaces a su almacen, asi que no se borra la carpeta;
# 'pnpm store prune' quita solo los paquetes que ya no usa ningun proyecto
# Se usa pnpm.cmd y no pnpm.ps1: el .ps1 de npm/nvm muestra los avisos de pnpm como errores rojos
# de PowerShell (NativeCommandError) y repite cada linea en el log
$exePnpm = Get-Command pnpm.cmd, pnpm.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($exePnpm) {
    $almacenPnpm = "$(& $exePnpm.Source store path 2>$null)".Trim()
    if ($almacenPnpm -and (Test-Path $almacenPnpm)) {
        $total += Invoke-LimpiezaComando 'pnpm, paquetes sin usar' $almacenPnpm $exePnpm.Source @('store', 'prune')
    }
}
# Go: cache de compilacion (se regenera al compilar). Los modulos descargados no se tocan.
if (Get-Command go -ErrorAction SilentlyContinue) {
    $cacheGo = "$(& go env GOCACHE 2>$null)".Trim()
    if ($cacheGo -and (Test-Path $cacheGo)) {
        $total += Invoke-LimpiezaComando 'Go, cache de compilacion' $cacheGo 'go' @('clean', '-cache')
    }
}
# Mas caches de desarrollo, cada una con el comando oficial de su herramienta y solo si esta instalada en
# Windows (lo de WSL no se toca aqui). Gradle y Cargo no estan a proposito: se limpian solos (Gradle borra lo
# que no se uso en 30 dias; Cargo, desde la 1.88, lo de 3 meses) y no tienen un comando oficial para hacerlo.
$cachesConComando = @(
    # Composer: zips descargados; vendor\ de cada proyecto tiene su propia copia
    @{ Texto = 'Composer (PHP), cache de descargas'; Exe = 'composer'; Carpeta = @('config', '--global', 'cache-dir')
       Limpiar = @('clear-cache', '--no-interaction'); PorEspacioLibre = $false }
    # uv: 'prune' solo quita lo que ya no se usa
    @{ Texto = 'uv (Python), entradas sin usar'; Exe = 'uv'; Carpeta = @('cache', 'dir')
       Limpiar = @('cache', 'prune'); PorEspacioLibre = $true }
    @{ Texto = 'Bun, cache de paquetes'; Exe = 'bun'; Carpeta = @('pm', 'cache')
       Limpiar = @('pm', 'cache', 'rm'); PorEspacioLibre = $true }
    # conda: --all = indices, tarballs, paquetes que no usa ningun entorno y logs (no toca los entornos)
    @{ Texto = 'conda, paquetes y descargas sin usar'; Exe = 'conda'; Carpeta = $null
       Limpiar = @('clean', '--all', '--yes'); PorEspacioLibre = $true }
)
foreach ($h in $cachesConComando) {
    $exe = Get-Command $h.Exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { continue }
    $carpeta = $null
    if ($h.Carpeta) {
        # La ultima linea con texto: antes puede haber avisos de la herramienta
        $carpeta = @(& $exe.Source @($h.Carpeta) 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })[-1]
        if (-not $carpeta -or -not (Test-Path -LiteralPath $carpeta)) { Log "  $($h.Texto): no hay cache" DarkGray; continue }
    }
    $total += Invoke-LimpiezaComando $h.Texto $carpeta $exe.Source $h.Limpiar -PorEspacioLibre:$h.PorEspacioLibre
}
if ($borrarPlaywright) {
    $liberado = 0
    foreach ($n in $navegadoresPlaywright) {
        Remove-Item -LiteralPath $n.Ruta -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable err
        if ($err) { Log "  en uso, omitido: $($n.Nombre)" DarkYellow }
        else { Log "  borrado: $($n.Nombre) (navegador de Playwright sin usar)" DarkGray; $liberado += $n.Bytes }
    }
    $liberado = [math]::Round($liberado / 1MB, 2)
    Log "  Playwright: $(Format-Tamano ($liberado * 1MB) -Detalle) liberados" Green
    $total += $liberado
} elseif ($navegadoresPlaywright) {
    Log "  navegadores de Playwright sin usar conservados ($(Format-Tamano $bytesPlaywright))" DarkGray
}
# node_modules de proyectos sin cambios hace tiempo: solo se informan (el usuario decide; se recuperan con
# npm install). Recorre la carpeta del usuario con un tiempo maximo.
Log "  buscando node_modules de proyectos sin cambios en $diasNodeModules dias (solo informa, no borra nada)..."
$nodeModulesViejos = Find-NodeModulesViejos $HOME $diasNodeModules
foreach ($n in $nodeModulesViejos.Proyectos) { Log "    $($n.Ruta) ($(Format-Tamano $n.Bytes))" DarkGray }
$textoBusqueda = if ($nodeModulesViejos.Incompleto) { ' (busqueda cortada por tiempo)' } else { '' }
Log "  $($nodeModulesViejos.Proyectos.Count) node_modules sin usar, $(Format-Tamano ([double]($nodeModulesViejos.Proyectos | Measure-Object Bytes -Sum).Sum))$textoBusqueda" DarkGray
if ($borrarNuget) {
    $total += Clear-Folders $carpetasNuget
} elseif ($bytesNuget -gt 0) {
    # Con 0 MB no hay nada que conservar: decirlo confundia (log del 28/11/2026)
    Log "  NuGet conservado ($(Format-Tamano $bytesNuget))" DarkGray
}
if ($borrarLogsPm2) {
    # Con PM2 en marcha sus logs estan abiertos: borrarlos no libera nada hasta reiniciarlo,
    # por eso se vacian con 'pm2 flush'. Con PM2 detenido se borran directamente.
    $pidPm2 = "$(Get-Content (Join-Path $carpetaPm2 'pm2.pid') -ErrorAction SilentlyContinue)".Trim()
    # El PID guardado puede haber quedado de otra sesion y ser ahora de otro programa: debe ser node
    $pm2Activo = $pidPm2 -match '^\d+$' -and
        [bool](Get-Process -Id $pidPm2 -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'node' })
    if (-not $pm2Activo) {
        Log "  Logs de PM2 (PM2 detenido: se borran)" Gray
        $total += Clear-Folder $carpetaLogsPm2
    } elseif (-not (Get-Command pm2 -ErrorAction SilentlyContinue)) {
        Log "  Logs de PM2 conservados: PM2 esta en marcha pero no se encontro el comando pm2" DarkYellow
    } else {
        Log "  Logs de PM2 (PM2 en marcha: pm2 flush)" Gray
        $antes = Get-FolderSize $carpetaLogsPm2
        # Sin los colores ANSI que pm2 pone en su salida
        & pm2 flush 2>&1 | ForEach-Object { "$_" -replace '\x1b\[[0-9;]*m', '' } | Where-Object { $_.Trim() } |
            ForEach-Object { Log "  $($_.Trim())" DarkGray }
        if ($LASTEXITCODE -ne 0) { Log "  pm2 flush termino con codigo $LASTEXITCODE" DarkYellow }
        $liberado = [math]::Round([math]::Max([double]0, $antes - (Get-FolderSize $carpetaLogsPm2)) / 1MB, 2)
        Log "  $(Format-Tamano ($liberado * 1MB) -Detalle) liberados" Green
        $total += $liberado
    }
} elseif ($bytesLogsPm2 -gt 0) {
    Log "  Logs de PM2 conservados ($(Format-Tamano $bytesLogsPm2))" DarkGray
}

# --- Paso 7: logs, volcados de memoria e informes de error de Windows ---
Start-Paso 7 "Paso 7: logs de Windows (CBS y DISM), volcados de memoria e informes de error"
$total += Clear-Folders @(
    "$env:SystemRoot\Logs\CBS",
    "$env:SystemRoot\Logs\DISM"
)
# Los volcados de memoria solo sirven para averiguar la causa de un pantallazo azul:
# si hubo uno hace poco (o no se pudo saber) se conservan
$cuelgues = Get-CuelguesRecientes $diasVolcados
if (-not $cuelgues) {
    Log "  volcados de memoria conservados: no se pudo leer el registro de eventos para saber si hubo un pantallazo azul" DarkYellow
} elseif ($cuelgues.UltimoPantallazo) {
    Log ("  volcados de memoria conservados: hubo un pantallazo azul el {0:dd/MM HH:mm} (sirven para averiguar la causa)" -f $cuelgues.UltimoPantallazo) DarkYellow
} else {
    Log "  volcados de memoria (sin pantallazos azules en los ultimos $diasVolcados dias)"
    $volcado = "$env:SystemRoot\MEMORY.DMP"
    if (Test-Path $volcado) {
        $bytes = (Get-Item $volcado -Force).Length
        Remove-Item $volcado -Force -ErrorAction SilentlyContinue -ErrorVariable err
        if ($err) { Log "  MEMORY.DMP en uso, omitido" DarkYellow }
        else {
            Log "  $volcado borrado ($(Format-Tamano $bytes))" Green
            $total += [math]::Round($bytes / 1MB, 2)
        }
    }
    $total += Clear-Folders @(
        "$env:SystemRoot\Minidump",
        "$env:SystemRoot\LiveKernelReports"
    )
}
# Informes de error de Windows ya enviados o en cola (los mismos que borra el Liberador de espacio)
$total += Clear-Folders @(
    "$env:ProgramData\Microsoft\Windows\WER\ReportArchive",
    "$env:ProgramData\Microsoft\Windows\WER\ReportQueue"
)

# --- Paso 8: cache de Delivery Optimization (comando oficial de Windows) ---
Start-Paso 8 "Paso 8: cache de Delivery Optimization"
# Se mide por el espacio libre del disco, no por el tamano de los archivos:
# esta cache usa archivos "reservados" que aparentan pesar el tamano completo
# de la actualizacion aunque en disco ocupen mucho menos
$libreAntes = (Get-PSDrive C).Free
try {
    # En otro proceso: la funcion escribe "Deleting..." con Write-Host, y en PS 5.1 el transcript lo
    # registra sin hora aunque se redirija (6>$null no sirve). Asi su salida llega como texto.
    $salidaDO = @(& powershell.exe -NoProfile -Command 'Delete-DeliveryOptimizationCache -Force -ErrorAction Stop' 2>&1)
    # Si falla, solo la primera linea del error (lo demas es la ubicacion y la categoria del error)
    if ($LASTEXITCODE -ne 0) { throw ("$(@($salidaDO | Where-Object { $_ -is [Management.Automation.ErrorRecord] })[0])".Trim()) }
    $liberado = [math]::Round([math]::Max([double]0, (Get-PSDrive C).Free - $libreAntes) / 1MB, 2)
    Log "  $(Format-Tamano ($liberado * 1MB) -Detalle) liberados (medido por el espacio libre del disco)" Green
    $total += $liberado
} catch {
    Log "  no se pudo vaciar: $($_.Exception.Message)" DarkYellow
}

# --- Paso 9 (opcional): limpieza de componentes de Windows con DISM ---
Start-Paso 9 "Paso 9 (opcional): limpieza profunda de Windows (restos de actualizaciones grandes y DISM)"
# Liberador de espacio de Windows: restos de la actualizacion grande, si se autorizo.
# Sin "Device Driver Packages": en tres ejecuciones (24 y 25/11/2026) libero 0 MB y tardo mas de
# 1 hora (trabado), 9 minutos y 20 (cortado por el tiempo maximo)
$categoriasLiberador = @()
$queLiberador = @()
if ($borrarRestos) {
    $categoriasLiberador += 'Previous Installations', 'Temporary Setup Files', 'Windows Upgrade Log Files', 'Setup Log Files'
    $queLiberador += 'restos de la actualizacion grande'
}
if ($categoriasLiberador) {
    Log "  Liberador de espacio de Windows ($($queLiberador -join ' y ')), puede tardar unos minutos..."
    $total += Invoke-LiberadorEspacio $categoriasLiberador
    if ($borrarRestos) {
        foreach ($r in @(Get-RestosActualizacion)) {
            Log "  quedo C:\$($r.Nombre) ($(Format-Tamano $r.Bytes)): el Liberador no lo borro" DarkYellow
        }
    }
}
if (-not $borrarRestos -and $restosActualizacion) {
    if ($restosActualizacion | Where-Object Reciente) {
        Log "  restos de actualizaciones conservados: tienen menos de $diasRestosActualizacion dias (actualizacion en curso, o aun se puede volver atras)" DarkGray
    } else {
        Log "  restos de actualizaciones conservados ($(Format-Tamano $bytesRestos))" DarkGray
    }
}
if ($hacerDism) {
    $libreAntes = (Get-PSDrive C).Free
    Log "  ejecutando DISM, no cierres esta ventana..."
    $codigo = Invoke-Herramienta dism.exe @('/Online', '/Cleanup-Image', '/StartComponentCleanup')
    if ($codigo -eq 0) {
        # DISM no informa cuanto borra: se mide por el espacio libre del disco
        $liberado = [math]::Round([math]::Max([double]0, (Get-PSDrive C).Free - $libreAntes) / 1MB, 2)
        Log "  DISM terminado: $(Format-Tamano ($liberado * 1MB) -Detalle) liberados" Green
        $total += $liberado
    } else {
        Log "  DISM termino con error (codigo $codigo)" Red
        # 0x800f0806: hay actualizaciones esperando un reinicio
        if ($codigo -eq -2146498554) {
            Log "  Windows tiene operaciones pendientes: reinicia el equipo y vuelve a ejecutar la limpieza" Yellow
        }
    }
} else {
    Log "  limpieza con DISM omitida" DarkYellow
}

# --- Paso 10 (opcional): revisar y reparar archivos de Windows ---
Start-Paso 10 "Paso 10 (opcional): reparacion del sistema"
if ($hacerReparacion) {
    # Punto de restauracion por si algo sale mal
    Log "  creando punto de restauracion..."
    $ultimoAntes = Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber | Select-Object -Last 1
    Checkpoint-Computer -Description 'Limpieza Windows' -RestorePointType MODIFY_SETTINGS `
        -ErrorAction SilentlyContinue -ErrorVariable errRP -WarningAction SilentlyContinue
    $ultimo = Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber | Select-Object -Last 1
    $fechaUltimo = if ($ultimo) { $ultimo.ConvertToDateTime($ultimo.CreationTime) }
    $textoFechaUltimo = if ($fechaUltimo) { $fechaUltimo.ToString('dd/MM/yyyy HH:mm') }   # "$fecha" sale como mes/dia
    if ($errRP) {
        Log "  no se pudo crear: $($errRP[0].Exception.Message)" DarkYellow
        Log "  (suele ser porque la Proteccion del sistema esta desactivada en C:)" DarkYellow
    } elseif ($ultimo -and $ultimo.SequenceNumber -ne $ultimoAntes.SequenceNumber) {
        Log "  punto de restauracion creado" Green
    } elseif ($fechaUltimo -and $fechaUltimo -gt (Get-Date).AddHours(-24)) {
        # Windows solo permite uno cada 24 horas; se usa el mas reciente
        Log "  ya hay uno de las ultimas 24 h, se usa ese: $textoFechaUltimo" Green
    } else {
        Log "  Windows no creo el punto de restauracion (sin mensaje de error); la reparacion sigue sin el" DarkYellow
    }

    Log "  DISM: reparando la imagen de Windows (puede quedarse un rato en el mismo %)..."
    $codigo = Invoke-Herramienta dism.exe @('/Online', '/Cleanup-Image', '/RestoreHealth')
    if ($codigo -eq 0) { Log "  DISM RestoreHealth terminado" Green }
    else { Log "  DISM RestoreHealth termino con error (codigo $codigo)" Red }

    Log "  SFC: revisando archivos del sistema..."
    $salidaSfc = New-Object 'System.Collections.Generic.List[string]'
    Invoke-Herramienta sfc.exe @('/scannow') -Unicode -Salida $salidaSfc | Out-Null
    $resultadoSfc = ConvertFrom-ResultadoSfc $salidaSfc
    if ($resultadoSfc) { Log "  SFC terminado: $resultadoSfc" Green }
    else { Log "  SFC terminado, pero no se reconocio su resultado (ver las lineas de arriba)" DarkYellow }
} else {
    Log "  reparacion omitida" DarkYellow
}
# Windows Update tarda 30-60 s en buscar: se consulta en segundo plano durante los pasos 11 a 16 y se recoge
# en el 17. Recien ahora: el paso 3 detiene su servicio y los pasos 9 y 10 trabajan con los componentes de
# Windows (DISM, SFC), y no conviene que la busqueda corra al mismo tiempo.
$trabajoWu = Start-ConsultaWindowsUpdate

# --- Paso 11: limpieza de Docker ---
# Va antes de compactar: lo que borra Docker queda libre dentro de su disco virtual,
# y solo vuelve a Windows cuando ese disco se compacta (paso 13)
Start-Paso 11 "Paso 11: limpieza de Docker"
if (-not $dockerInstalado) {
    Log "  Docker no esta instalado: se omite" DarkGray
} elseif (-not $dockerActivo) {
    Log "  Docker no esta en marcha (Docker Desktop cerrado): se omite" DarkYellow
} else {
    # Sin riesgo: nada de esto lo usa ningun contenedor ni contiene datos (los volumenes no se tocan nunca)
    $limpiezasDocker = @(
        @{ Texto = 'contenedores detenidos'; Argumentos = @('container', 'prune', '-f') },
        @{ Texto = 'imagenes huerfanas';     Argumentos = @('image', 'prune', '-f') },
        @{ Texto = 'cache de compilacion';   Argumentos = @('builder', 'prune', '-f') },
        @{ Texto = 'redes sin usar';         Argumentos = @('network', 'prune', '-f') }
    )
    foreach ($l in $limpiezasDocker) {
        $salida = & docker @($l.Argumentos) 2>&1
        if ($LASTEXITCODE -ne 0) {
            Log "  $($l.Texto): error (codigo $LASTEXITCODE): $(($salida | Select-Object -Last 1))" Red
            continue
        }
        # Docker informa lo recuperado en una linea "Total reclaimed space: X" o "Total: X"
        $lineaTotal = $salida | Where-Object { "$_" -match '^Total' } | Select-Object -Last 1
        if ($lineaTotal) {
            $bytes = ConvertFrom-TamanoDocker $lineaTotal
            $dockerLiberado += $bytes
            Log ("  {0}: {1}" -f $l.Texto, (Format-Tamano $bytes -Detalle))
        } else {
            Log "  $($l.Texto): nada que borrar"
        }
    }

    # Imagenes sin usar: solo si se autorizo, y solo las que se listaron en la pregunta
    if ($borrarImagenesDocker) {
        foreach ($img in $imagenesDockerSinUso) {
            $salida = & docker rmi $img.Nombre 2>&1
            if ($LASTEXITCODE -eq 0) {
                Log ("  imagen borrada: {0} ({1})" -f $img.Nombre, (Format-Tamano $img.Bytes -Detalle))
                $imagenesDockerBorradas += $img
            } else {
                # Por ejemplo, si se empezo a usar despues de la pregunta
                Log "  no se pudo borrar la imagen $($img.Nombre): $(($salida | Select-Object -Last 1))" DarkYellow
            }
        }
        # Las capas compartidas entre imagenes se cuentan una vez por Id; es un maximo aproximado
        $dockerLiberado += ($imagenesDockerBorradas | Sort-Object Id -Unique | Measure-Object Bytes -Sum).Sum
    } elseif ($imagenesDockerSinUso) {
        Log "  imagenes sin usar conservadas: $listaImagenes" DarkGray
    }

    Log ("  Docker: {0} liberados dentro de su disco virtual" -f (Format-Tamano $dockerLiberado -Detalle)) Green
    if (-not $hacerCompactar -and $dockerLiberado -gt 0) {
        Log "  (para que ese espacio vuelva a Windows hay que compactar los discos virtuales: paso 13)" DarkGray
    }
}

# --- Paso 12 (opcional): actualizar los paquetes de Linux en WSL ---
# Va antes de compactar: WSL tiene que estar encendido, y lo que libera apt-get clean
# vuelve a Windows al compactar (paso 13)
Start-Paso 12 "Paso 12 (opcional): paquetes de Linux en WSL (apt)"
if (-not $distrosApt) {
    Log "  no hay distribuciones WSL con apt: se omite" DarkGray
} elseif ($actualizarWsl) {
    foreach ($distro in $distrosApt) { $actualizacionesWsl += Update-PaquetesWsl $distro }
} else {
    Log "  actualizacion de WSL omitida" DarkYellow
}

# --- Paso 13 (opcional): compactar los discos virtuales de Docker y WSL ---
Start-Paso 13 "Paso 13 (opcional): compactar discos virtuales de Docker/WSL"
if ($hacerCompactar) {
    $dockerExe = "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
    $dockerAbierto = [bool](Get-Process 'Docker Desktop' -ErrorAction SilentlyContinue)

    # fstrim marca como libres los bloques borrados dentro de Linux; sin esto la compactacion no
    # recupera lo borrado (pasaba con Docker: se borraban 1.3 GB de imagenes y el disco no bajaba)
    foreach ($d in Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss -ErrorAction SilentlyContinue) {
        $distro = (Get-ItemProperty $d.PSPath).DistributionName
        if ($distro -like 'docker-desktop*') {
            # Los datos de Docker (docker_data.vhdx) estan montados en esta ruta de su maquina virtual,
            # y solo mientras Docker Desktop esta en marcha
            if (-not $dockerAbierto) {
                Log "  Docker Desktop esta cerrado: no se puede liberar dentro de sus datos (se compacta igual, pero recupera menos)" DarkYellow
                continue
            }
            Log "  liberando bloques sin uso dentro de los datos de Docker (fstrim)..."
            & wsl.exe -d $distro -u root -- fstrim /mnt/docker-desktop-disk 2>&1 | Out-Null
        } else {
            Log "  liberando bloques sin uso dentro de $distro (fstrim)..."
            & wsl.exe -d $distro -u root -- fstrim -a 2>&1 | Out-Null
        }
        if ($LASTEXITCODE -ne 0) {
            Log "  fstrim fallo en $distro (codigo $LASTEXITCODE): se compacta igual, pero puede recuperar menos" DarkYellow
        }
    }
    if ($dockerAbierto) {
        Log "  cerrando Docker Desktop..."
        Get-Process 'Docker Desktop', 'com.docker.backend', 'com.docker.build' -ErrorAction SilentlyContinue |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Log "  apagando WSL..."
    $enMarcha = Stop-Wsl
    if ($enMarcha.Count -gt 0) {
        Log "  WSL sigue en marcha despues de apagarlo ($($enMarcha -join ', ')): esos discos pueden no compactarse" DarkYellow
    }

    foreach ($v in $discosVirtuales) {
        $antes = (Get-Item $v.Ruta).Length
        # Algo puede volver a encender WSL despues del apagado: el 03/12/2026 la maquina virtual arranco
        # 4 s despues de "wsl --shutdown" (lo lanzo un proceso que ya no existia al revisarlo) y el disco
        # de Ubuntu dio "en uso por otro proceso". Antes de cada disco se mira si hay distros en marcha.
        $enMarcha = Get-DistrosEnMarcha
        if ($enMarcha.Count -gt 0) {
            Log "  WSL se volvio a encender ($($enMarcha -join ', ')): se apaga de nuevo antes de compactar $($v.Nombre)" DarkYellow
            $enMarcha = Stop-Wsl
        }
        Log ("  compactando {0} ({1:N2} GB), puede tardar unos minutos..." -f $v.Nombre, ($antes / 1GB))
        $r = Invoke-CompactarVhdx $v.Ruta
        if ($r.Codigo -ne 0) {
            # Un solo reintento, despues de apagar WSL otra vez: si sigue en uso, lo tiene otro programa
            $enMarcha = Get-DistrosEnMarcha
            $quien = if ($enMarcha.Count -gt 0) { "en marcha: $($enMarcha -join ', ')" } else { 'ninguna distro en marcha' }
            Log "  $($v.Nombre) no se pudo compactar (codigo $($r.Codigo), $quien): se apaga WSL y se reintenta una vez..." DarkYellow
            Log "    diskpart: $($r.Error)" DarkGray
            $null = Stop-Wsl
            $r = Invoke-CompactarVhdx $v.Ruta
        }
        $codigo = $r.Codigo
        $despues = (Get-Item $v.Ruta).Length
        # Se mide por lo que achico el .vhdx (no es disperso, asi que es lo que se libero en C:).
        # El espacio libre de C: no sirve aqui: al apagar WSL, Windows borra su swap.vhdx de %TEMP%
        # unos segundos despues y eso se contaba como compactacion (~1.2 GB de mas el 17/11/2026).
        $liberado = [math]::Round([math]::Max([double]0, $antes - $despues) / 1MB, 2)
        $compactados += [pscustomobject]@{ Nombre = $v.Nombre; Antes = $antes; Despues = $despues; Ok = ($codigo -eq 0) }
        if ($codigo -eq 0) {
            Log ("  {0}: {1:N2} GB -> {2:N2} GB, {3} liberados" -f $v.Nombre, ($antes / 1GB), ($despues / 1GB), (Format-Tamano ($liberado * 1MB) -Detalle)) Green
            $total += $liberado
        } else {
            Log "  no se pudo compactar $($v.Nombre) tampoco al reintentar (codigo $codigo): $($r.Error)" Red
        }
    }

    if ($dockerAbierto) {
        if (Test-Path $dockerExe) {
            # Abrirlo a traves del Explorador para que no quede ejecutandose como administrador
            Log "  volviendo a abrir Docker Desktop..."
            Start-Process explorer.exe -ArgumentList "`"$dockerExe`""
        } else {
            Log "  Docker Desktop estaba abierto pero no esta en $dockerExe : abrelo a mano" DarkYellow
        }
    }
} elseif (-not $discosVirtuales) {
    # Sin discos no se pregunta: "omitida" en amarillo parecia algo que el usuario rechazo (04/12/2026)
    Log "  no hay discos virtuales de Docker ni WSL: se omite" DarkGray
} else {
    Log "  compactacion omitida" DarkYellow
}

# --- Paso 14: TRIM del SSD (despues de compactar, para que el SSD sepa lo que se libero) ---
Start-Paso 14 "Paso 14: optimizacion (TRIM) del SSD"
$discoC = Get-PhysicalDisk | Where-Object DeviceId -eq (Get-Partition -DriveLetter C).DiskNumber
if ($discoC.MediaType -eq 'SSD') {
    $inicioTrim = Get-Date
    $salidaTrim = Optimize-Volume -DriveLetter C -ReTrim -Verbose -ErrorAction SilentlyContinue -ErrorVariable errTrim 4>&1
    ConvertFrom-SalidaTrim $salidaTrim | ForEach-Object { Log "  $_" DarkGray }
    if ($errTrim) {
        # El error solo dice "Failed"; el motivo esta en el evento 264 del optimizador (Application).
        # Caso real del 25/11/2026: "El bit de integridad esta establecido en este volumen" (0x89000015),
        # porque C: tenia una reparacion pendiente que chkdsk no podia hacer
        $evTrim = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Microsoft-Windows-Defrag'; Id = 264; StartTime = $inicioTrim.AddSeconds(-5) } -MaxEvents 1 -ErrorAction SilentlyContinue
        $trimError = if ($evTrim) { ($evTrim.Message -split ' (?:debido a|due to): ', 2)[-1].Trim() } else { "$($errTrim[0].Exception.Message)".Trim() }
        Log "  el TRIM no se pudo hacer: $trimError" DarkYellow
    } else {
        Log "  TRIM terminado" Green
    }
} else {
    Log "  C: no es SSD, se omite" DarkYellow
}

# --- Paso 15: conservar solo los puntos de restauracion mas recientes ---
Start-Paso 15 "Paso 15: puntos de restauracion (se conservan los $maxPuntos mas recientes)"
$puntos = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber)
Log "  hay $($puntos.Count) punto(s) de restauracion (al empezar la limpieza habia $($listaPuntosInicio.Count))"
# Los que habia al empezar y ya no estan, antes de que este paso borre nada: los quito Windows
$puntosQuitadosPorWindows = Select-PuntosQuitados $listaPuntosInicio $puntos
foreach ($p in $puntosQuitadosPorWindows) {
    Log "  Windows quito solo, durante la limpieza: $($p.ConvertToDateTime($p.CreationTime).ToString('dd/MM/yyyy HH:mm')) - $($p.Description)" DarkGray
}
if ($puntos.Count -gt $maxPuntos) {
    # API oficial de Windows: borra un punto concreto por su numero, sin tocar otras instantaneas
    Add-Type -Namespace Win32 -Name SrClient -MemberDefinition `
        '[DllImport("srclient.dll")] public static extern int SRRemoveRestorePoint(int index);'
    foreach ($p in $puntos[0..($puntos.Count - $maxPuntos - 1)]) {
        # ToString explicito: "$fecha" usa el formato de EE. UU. (mes/dia) aunque Windows este en espanol
        $fecha = $p.ConvertToDateTime($p.CreationTime).ToString('dd/MM/yyyy HH:mm')
        $codigo = [Win32.SrClient]::SRRemoveRestorePoint([int]$p.SequenceNumber)
        if ($codigo -eq 0) { Log "  borrado el mas viejo: $fecha - $($p.Description)" DarkGray }
        else { Log "  no se pudo borrar $fecha - $($p.Description) (codigo $codigo)" DarkYellow }
    }
}
foreach ($p in Get-ComputerRestorePoint -ErrorAction SilentlyContinue) {
    Log "  conservado: $($p.ConvertToDateTime($p.CreationTime).ToString('dd/MM/yyyy HH:mm')) - $($p.Description)" Green
}
# Windows tambien borra instantaneas solo, al crear un punto nuevo si los puntos pasan de su limite de espacio
# (lib\salud.ps1). Sin esto, el resumen mostraba que los puntos bajaron sin que este paso borrara nada.
$instantaneasPorLimite = Get-InstantaneasPorLimite $inicioLimpieza
if ($null -eq $instantaneasPorLimite) {
    Log "  no se pudo leer si Windows borro instantaneas por el limite de espacio (registro System)" DarkYellow
} elseif ($instantaneasPorLimite -gt 0) {
    Log "  Windows borro $instantaneasPorLimite instantanea(s) vieja(s) de C: durante la limpieza, por el limite de espacio de los puntos (evento volsnap 33)" DarkGray
}

# --- Paso 16: aplicaciones desactualizadas (winget) ---
Start-Paso 16 "Paso 16: aplicaciones desactualizadas (winget)"
$appsActualizadas = @()
$appsFallidas = @()
$appsOmitidas = @()
$appsNoAplican = @()   # winget las lista pero no las puede actualizar (version de pago, version que no lee bien)
# Apps que se actualizan solas y que winget no debe tocar:
# - App Installer: actualizarlo cierra el propio winget a mitad de camino
# - Edge: winget falla siempre ("install technology is different"); Edge Update lo mantiene al dia
# - Spotify: su instalador se niega a correr como administrador (codigo -1978335146); se actualiza sola
$appsAutoactualizables = @{
    # Solo el como o el porque: el resumen ya las muestra bajo "Se actualizan solas" (el 03/12/2026 salia
    # "Se actualizan solas" y debajo "motivo: se actualiza sola (...)")
    'Microsoft.AppInstaller' = 'desde la Microsoft Store'
    'Microsoft.Edge'         = 'con Edge Update'
    'Spotify.Spotify'        = 'su instalador no funciona como administrador'
}
# Apps cuyo instalador se cancela si estan abiertas, y que el script nunca cierra (puede haber archivos sin
# guardar). Id de winget -> proceso. Caso real del 26/11/2026: VS Code abierto, el instalador vio "Visual
# Studio Code esta ejecutandose", cancelo solo y winget devolvio -1978335226 con la ruta de su log como motivo.
# Epic y ShareX: el 27/11/2026, en otro equipo, fallaron con los codigos de "fallo el instalador" (-1978335159,
# -1978335226) y "desinstalacion cancelada" (1602); los dos arrancan con Windows. Epic Online Services se
# desinstala junto con el launcher, asi que tambien se salta si el launcher esta abierto.
$appsSiAbiertas = @{
    'Microsoft.VisualStudioCode'   = 'Code'
    'EpicGames.EpicGamesLauncher'  = 'EpicGamesLauncher'
    'EpicGames.EpicOnlineServices' = 'EpicGamesLauncher'
    'ShareX.ShareX'                = 'ShareX'
}
$appsDisponibles = @(Get-AppsDesactualizadas $trabajoWinget)
$estadoWingetInicial = $estadoWinget
if ($estadoWinget -in 'ok', 'al dia') {
    Log "  $($appsDisponibles.Count) aplicacion(es) con actualizacion disponible"
} else {
    Log "  no se pudo consultar winget: $estadoWinget" Red
}
# Se intento actualizar solo si se pidio y habia algo que actualizar (no todas pueden ser autoactualizables)
$seActualizo = $hacerActualizar -and $appsDisponibles.Count -gt 0
if ($seActualizo) {
    foreach ($app in $appsDisponibles) {
        if ($appsAutoactualizables.ContainsKey($app.Id)) {
            $motivo = $appsAutoactualizables[$app.Id]
            Log "  omitido $($app.Nombre): se actualiza sola ($motivo)" DarkGray
            $appsOmitidas += $app | Add-Member -NotePropertyName Motivo -NotePropertyValue $motivo -PassThru -Force
            continue
        }
        if ($appsSiAbiertas.ContainsKey($app.Id) -and (Get-Process $appsSiAbiertas[$app.Id] -ErrorAction SilentlyContinue)) {
            $motivo = 'estaba abierta (no se cierra): se actualiza sola o en la proxima limpieza con la app cerrada'
            Log "  omitido $($app.Nombre): $motivo" DarkGray
            $appsOmitidas += $app | Add-Member -NotePropertyName Motivo -NotePropertyValue $motivo -PassThru -Force
            continue
        }
        Log "  actualizando $($app.Nombre) ($($app.Instalada) -> $($app.Disponible))..."
        $encAnterior = [Console]::OutputEncoding
        [Console]::OutputEncoding = [Text.Encoding]::UTF8
        try {
            $salida = & winget.exe upgrade --id $app.Id --exact --silent --accept-package-agreements `
                --accept-source-agreements --disable-interactivity 2>&1
        } finally {
            [Console]::OutputEncoding = $encAnterior
        }
        $codigo = $LASTEXITCODE
        # Del texto de winget solo interesa la ultima linea (el resultado); se descartan animaciones
        $resultado = $salida | ForEach-Object { ("$_" -split "`r")[-1].Trim() } |
            Where-Object { $_ -and $_ -notmatch '^[\s\-\\|/]+$' } | Select-Object -Last 1
        # Algunos instaladores terminan pidiendo reiniciar y winget lo informa con un codigo distinto de 0
        # (-1978334967 = "reinicia para terminar") aunque la app quedo instalada: no contarlo como error
        $instalada = ($codigo -in 0, -1978334967) -or [bool]($salida -match 'Successfully installed')
        if ($instalada) {
            Log "    OK: $resultado" Green
            if (Test-WingetPideReabrir $salida) {
                $motivo = 'se termina de actualizar al volver a abrirla'
                Log "    $($app.Nombre) $motivo (hasta entonces winget la sigue listando)" DarkGray
                $app = $app | Add-Member -NotePropertyName Motivo -NotePropertyValue $motivo -PassThru -Force
            }
            $appsActualizadas += $app
        } else {
            # El texto original de winget queda en el log; al resumen va el motivo en palabras
            $fallo = ConvertFrom-ResultadoWinget $codigo $resultado $app.Id
            Log "    ERROR (codigo $codigo): $resultado" Red
            # Si el motivo es el mismo texto de winget, no se repite (el 04/12/2026 salia dos veces seguidas)
            if ($fallo.Motivo -ne "$resultado (codigo $codigo)") { Log "    motivo: $($fallo.Motivo)" DarkYellow }
            $app = $app | Add-Member -NotePropertyName Motivo -NotePropertyValue $fallo.Motivo -PassThru -Force
            if ($fallo.Tipo -eq 'NoAplica') { $appsNoAplican += $app } else { $appsFallidas += $app }
        }
    }
} elseif (-not $hacerActualizar) {
    Log "  actualizacion omitida (solo se listan en el resumen)" DarkYellow
}
# Lo que sigue pendiente despues de actualizar (sin repetir las que fallaron ni las que se actualizan solas)
$appsPendientes = if ($seActualizo) {
    @(Get-AppsDesactualizadas | Where-Object { $_.Id -notin $appsFallidas.Id -and $_.Id -notin $appsOmitidas.Id -and $_.Id -notin $appsNoAplican.Id -and -not $appsAutoactualizables.ContainsKey($_.Id) })
} else { $appsDisponibles }
# winget a veces dice que instalo bien pero despues la sigue listando con la misma version disponible
# (Google Play Games, 27/11/2026: paso de 26.11.x a 159.x y winget no compara bien las dos numeraciones).
# No es un fallo que se pueda resolver: va con las que winget no puede actualizar, no con las fallidas.
if ($seActualizo) {
    # Las que esperan a que se vuelva a abrir (Motivo) siguen como actualizadas y no van a pendientes
    $esperanReabrir = @($appsActualizadas | Where-Object { $_.Motivo })
    $appsPendientes = @($appsPendientes | Where-Object { $_.Id -notin $esperanReabrir.Id })
    $sinEfecto = @($appsActualizadas | Where-Object { -not $_.Motivo -and $_.Id -in $appsPendientes.Id })
    if ($sinEfecto) {
        $motivo = 'winget la instala pero la sigue listando (no compara bien sus versiones): se puede ignorar'
        foreach ($app in $sinEfecto) { Log "  $($app.Nombre): $motivo" DarkYellow }
        $appsActualizadas = @($appsActualizadas | Where-Object { $_.Id -notin $sinEfecto.Id })
        $appsPendientes = @($appsPendientes | Where-Object { $_.Id -notin $sinEfecto.Id })
        $appsNoAplican += $sinEfecto | Add-Member -NotePropertyName Motivo -NotePropertyValue $motivo -PassThru -Force
    }
}

# --- Paso 17: revision de salud del equipo (solo lectura: no cambia nada) ---
# Windows Update, sistema de archivos, errores de hardware, seguridad y respaldo. El resultado va al
# resumen; el detalle (titulos de actualizaciones, etc.) queda aqui en el log.
Start-Paso 17 "Paso 17: revision de salud del equipo (solo lectura)"
$discoSistema = Get-PhysicalDisk | Where-Object DeviceId -eq (Get-Partition -DriveLetter C).DiskNumber
# Windows Update ya se consulto en segundo plano (se empezo despues del paso 10); si fallo, se repite aqui
$consultaWu = Receive-TrabajoConLimite $trabajoWu 300
$wuPrevia = if ($consultaWu.Ok) { @($consultaWu.Resultado)[0] }
if (-not $wuPrevia -or $wuPrevia.Error) {
    $motivo = if ($wuPrevia.Error) { $wuPrevia.Error } elseif ($consultaWu.Error) { $consultaWu.Error } else { 'sin resultado' }
    Log "  la consulta de Windows Update en segundo plano fallo ($motivo): se repite ahora" DarkYellow
    $wuPrevia = $null
}
$salud = Get-SaludEquipo $discoSistema $true $wuPrevia
Stop-Paso

# Cuanto tardo cada paso, y si alguno de los que hacen siempre lo mismo tardo mucho mas que de costumbre
$segundosLimpieza = (@($duracionPasos.Values) | Measure-Object -Sum).Sum
Log ("Duracion: {0:N0} min. Por paso (s): {1}" -f ($segundosLimpieza / 60), (ConvertTo-TextoPasos $duracionPasos)) DarkGray
$pasosLentos = @(Get-PasosLentos $archivoHistorial $duracionPasos)
foreach ($p in $pasosLentos) {
    Log ("  el paso {0} tardo {1:N0} min; lo normal es {2:N0} min" -f $p.Paso, ($p.Segundos / 60), ($p.Normal / 60)) DarkYellow
}
$pasosLargos = @(Get-PasosLargos $duracionPasos | Sort-Object Segundos -Descending)
foreach ($p in $pasosLargos) {
    Log ("  el paso {0} tardo mas de 1 h ({1:N0} min)" -f $p.Paso, ($p.Segundos / 60)) DarkYellow
}
# Lo que ocupan los puntos de restauracion ahora (despues del paso 15, que borra los viejos)
$puntosFin = Get-EspacioPuntos
if ($null -ne $puntosInicio -and $null -ne $puntosFin) {
    Log ("Puntos de restauracion: {0} -> {1}" -f (Format-Tamano $puntosInicio), (Format-Tamano $puntosFin)) DarkGray
}

Log "=== Limpieza completada ===" Cyan

# ======================================================================
# Resumen final (lib\resumen.ps1): va al final de todo para que quede a la vista antes de cerrar
# ======================================================================
# Programas que arrancan con Windows (solo informa, no desactiva nada)
# Solo el usuario actual y los de todo el equipo: como administrador tambien
# aparecen las cuentas internas de Windows (S-1-5-18/19/20), que no interesan
$miSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$inicio = @(Get-CimInstance Win32_StartupCommand |
    Where-Object { $_.Location -notlike 'HKU\*' -or $_.Location -like "HKU\$miSid\*" } |
    Where-Object { Test-InicioHabilitado $_ })

$unidadC = Get-PSDrive C
Show-Resumen @{
    EsAdmin          = $true
    DiscoC           = $discoSistema
    Salud            = $salud
    Total            = $total
    LibreInicio      = $libreInicio
    LibreFin         = $unidadC.Free
    TamanoC          = $unidadC.Used + $unidadC.Free
    Anterior         = Get-UltimaEjecucion $archivoHistorial
    Tendencia        = Get-TendenciaEspacio $archivoHistorial $unidadC.Free ($unidadC.Used + $unidadC.Free)
    Compactados      = $compactados
    TrimError        = $trimError
    DockerInstalado  = $dockerInstalado
    DockerActivo     = $dockerActivo
    DockerLiberado   = $dockerLiberado
    DockerImagenes   = $imagenesDockerBorradas
    Inicio           = $inicio
    EstadoWinget     = $estadoWingetInicial
    SeActualizo      = $seActualizo
    AppsDisponibles  = $appsDisponibles
    AppsActualizadas = $appsActualizadas
    AppsFallidas     = $appsFallidas
    AppsPendientes   = $appsPendientes
    AppsOmitidas     = $appsOmitidas
    AppsNoAplican    = $appsNoAplican
    PuntosInicio     = $puntosInicio
    PuntosFin        = $puntosFin
    InstantaneasPorLimite = $instantaneasPorLimite
    PuntosQuitadosPorWindows = $puntosQuitadosPorWindows.Count
    HizoReparacion   = $hacerReparacion
    ResultadoSfc     = $resultadoSfc
    PasosLargos      = $pasosLargos
    DistrosApt       = $distrosApt
    ActualizarWsl    = $actualizarWsl
    ActualizacionesWsl = $actualizacionesWsl
    SegundosLimpieza = $segundosLimpieza
    PasosLentos      = $pasosLentos
    NodeModulesViejos = $nodeModulesViejos
}

# --- Historial (lib\historial.ps1): se guarda despues del resumen para incluir los avisos ---
try {
    $cantidad = Add-Ejecucion $archivoHistorial $total $unidadC.Free $avisosResumen $duracionPasos
    Log "Historial: ejecucion guardada ($cantidad registrada(s) en historial.csv)" DarkGray
} catch {
    Log "Historial: no se pudo guardar: $($_.Exception.Message)" DarkYellow
}

# --- Envio del resumen por correo (lib\correo.ps1, configurado en correo.json) ---
try {
    $configCorreo = Get-ConfigCorreo (Join-Path $PSScriptRoot 'correo.json')
    if (-not $configCorreo) {
        Log "Correo: no configurado (no existe correo.json)" DarkGray
    } elseif ($configCorreo.activo -eq $false) {
        Log "Correo: desactivado en correo.json" DarkGray
    } else {
        $liberadoTexto = if ($total -ge 1024) { '{0:N1} GB' -f ($total / 1024) } else { '{0:N0} MB' -f $total }
        $asunto = "Limpieza $env:COMPUTERNAME - $(Get-Date -Format 'dd/MM/yyyy HH:mm') - $liberadoTexto liberados"
        if ($avisosResumen -gt 0) { $asunto += " - $avisosResumen aviso(s)" }
        $pie = "Enviado por limpiar.ps1 desde $env:COMPUTERNAME. Log completo en $logFile"
        $idCorreo = Send-ResumenCorreo $configCorreo $asunto (Get-ResumenHtml $pie)
        Log "Correo: resumen enviado a $($configCorreo.para) (id $idCorreo)" Green
    }
} catch {
    Log "Correo: no se pudo enviar el resumen: $($_.Exception.Message)" Red
}
Log "Log completo: $logFile" DarkGray
Stop-Transcript | Out-Null
# Ya no se escribe nada mas: se devuelve la seleccion con el mouse para poder copiar el resumen
Restore-ModoConsola $modoConsola

Write-Host ""
# Descartar teclas presionadas durante la ejecucion, para que no cierren la ventana solas
$Host.UI.RawUI.FlushInputBuffer()
Write-Host "Presiona Enter para cerrar..." -ForegroundColor Yellow
# Solo Enter cierra: Alt+Tab, la tecla Windows, Ctrl, teclas multimedia, etc. no
do { $tecla = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown') } until ($tecla.VirtualKeyCode -eq 13)
