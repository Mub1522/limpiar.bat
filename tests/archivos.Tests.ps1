# Pruebas de las funciones que miden y borran carpetas. Trabajan solo dentro de TestDrive
# (una carpeta temporal que Pester crea y borra): nunca tocan carpetas reales del equipo.

. (Join-Path $PSScriptRoot 'cargar.ps1')

# Crea un archivo de $bytes bytes con la fecha de modificacion indicada
function New-ArchivoPrueba($ruta, $bytes, $horasAtras = 0) {
    New-Item -ItemType Directory -Force (Split-Path $ruta -Parent) | Out-Null
    [IO.File]::WriteAllBytes($ruta, (New-Object byte[] $bytes))
    (Get-Item $ruta).LastWriteTime = (Get-Date).AddHours(-$horasAtras)
}

Describe 'Get-ContenidoRecursivo (reemplaza a Get-ChildItem -Recurse, CLAUDE.md 6.1)' {
    New-ArchivoPrueba "$TestDrive\rec\n0.bin" 1
    New-ArchivoPrueba "$TestDrive\rec\a\n1.bin" 1
    New-ArchivoPrueba "$TestDrive\rec\a\b\n2.bin" 1
    New-ArchivoPrueba "$TestDrive\fuera\ajeno.bin" 1
    cmd /c mklink /J "$TestDrive\rec\enlace" "$TestDrive\fuera" | Out-Null

    It 'devuelve archivos y carpetas de todos los niveles' {
        $nombres = @(Get-ContenidoRecursivo "$TestDrive\rec" | ForEach-Object Name)
        foreach ($n in 'n0.bin', 'a', 'n1.bin', 'b', 'n2.bin') { $nombres -contains $n | Should Be $true }
    }
    It 'no entra en enlaces (junctions), igual que Get-ChildItem -Recurse' {
        $nombres = @(Get-ContenidoRecursivo "$TestDrive\rec" | ForEach-Object Name)
        $nombres -contains 'enlace' | Should Be $true
        $nombres -contains 'ajeno.bin' | Should Be $false
    }
    It 'con -Profundidad baja solo esos niveles (como -Depth)' {
        $nombres = @(Get-ContenidoRecursivo "$TestDrive\rec" -Profundidad 1 | ForEach-Object Name)
        $nombres -contains 'n1.bin' | Should Be $true
        $nombres -contains 'n2.bin' | Should Be $false
    }
    It 'no devuelve nada ni falla si la carpeta no existe' {
        @(Get-ContenidoRecursivo "$TestDrive\no-existe").Count | Should Be 0
    }
}

Describe 'Get-FolderSize' {
    It 'suma los archivos de todas las subcarpetas' {
        New-ArchivoPrueba "$TestDrive\tam\a.bin" 1000
        New-ArchivoPrueba "$TestDrive\tam\sub\b.bin" 2000
        New-ArchivoPrueba "$TestDrive\tam\sub\otra\c.bin" 3000
        Get-FolderSize "$TestDrive\tam" | Should Be 6000
    }

    It 'devuelve vacio si la carpeta no existe' {
        Get-FolderSize "$TestDrive\no-existe" | Should BeNullOrEmpty
    }
}

Describe 'Clear-Folder' {
    It 'borra el contenido pero no la carpeta, y devuelve los MB liberados' {
        New-ArchivoPrueba "$TestDrive\limpiar\a.bin" 1MB
        New-ArchivoPrueba "$TestDrive\limpiar\sub\b.bin" 1MB
        $liberado = Clear-Folder "$TestDrive\limpiar"
        $liberado | Should Be 2
        Test-Path "$TestDrive\limpiar" | Should Be $true
        @(Get-ChildItem "$TestDrive\limpiar" -Force).Count | Should Be 0
    }

    It 'con -HorasMinimas conserva lo reciente (pasos 1 y 2)' {
        New-ArchivoPrueba "$TestDrive\temp\viejo.tmp" 1000 -horasAtras 48
        New-ArchivoPrueba "$TestDrive\temp\nuevo.tmp" 1000 -horasAtras 1
        Clear-Folder "$TestDrive\temp" -HorasMinimas 24 | Out-Null
        Test-Path "$TestDrive\temp\viejo.tmp" | Should Be $false
        Test-Path "$TestDrive\temp\nuevo.tmp" | Should Be $true
    }

    It 'conserva una carpeta vieja si algo dentro se modifico hace poco' {
        # Caso real: el scratchpad de Claude Code se borro a mitad de una sesion (CLAUDE.md 6.4)
        New-ArchivoPrueba "$TestDrive\temp2\programa\viejo.dat" 1000 -horasAtras 72
        New-ArchivoPrueba "$TestDrive\temp2\programa\en-uso\nuevo.dat" 1000 -horasAtras 1
        (Get-Item "$TestDrive\temp2\programa").LastWriteTime = (Get-Date).AddHours(-72)
        New-ArchivoPrueba "$TestDrive\temp2\abandonada\viejo.dat" 1000 -horasAtras 72
        (Get-Item "$TestDrive\temp2\abandonada").LastWriteTime = (Get-Date).AddHours(-72)
        Clear-Folder "$TestDrive\temp2" -HorasMinimas 24 | Out-Null
        Test-Path "$TestDrive\temp2\programa\en-uso\nuevo.dat" | Should Be $true
        Test-Path "$TestDrive\temp2\programa\viejo.dat" | Should Be $true
        Test-Path "$TestDrive\temp2\abandonada" | Should Be $false
    }

    It 'no falla si la carpeta no existe' {
        Clear-Folder "$TestDrive\no-existe" | Should Be 0
    }
}

Describe 'Clear-Folders' {
    It 'salta las carpetas que no existen y suma lo de las demas' {
        New-ArchivoPrueba "$TestDrive\varias\uno\a.bin" 1MB
        New-ArchivoPrueba "$TestDrive\varias\dos\b.bin" 1MB
        $liberado = Clear-Folders @("$TestDrive\varias\uno", "$TestDrive\varias\no-existe", "$TestDrive\varias\dos")
        $liberado | Should Be 2
    }
}

Describe 'Get-CarpetasCache (paso 4, apps de chat)' {
    $raiz = "$TestDrive\app"
    foreach ($c in 'Cache\Cache_Data', 'Code Cache\js', 'GPUCache', 'Partitions\p1\Cache', 'Local Storage\leveldb', 'Session Storage', 'cache') {
        New-Item -ItemType Directory -Force (Join-Path $raiz $c) | Out-Null
    }
    $encontradas = @(Get-CarpetasCache $raiz | ForEach-Object { Split-Path $_ -Leaf })

    It 'encuentra Cache, Code Cache y GPUCache, tambien dentro de subcarpetas' {
        $encontradas -contains 'Code Cache' | Should Be $true
        $encontradas -contains 'GPUCache' | Should Be $true
        @($encontradas | Where-Object { $_ -ceq 'Cache' }).Count | Should Be 2
    }

    It 'nunca devuelve sesiones ni datos guardados' {
        $encontradas -contains 'Local Storage' | Should Be $false
        $encontradas -contains 'Session Storage' | Should Be $false
        $encontradas -contains 'leveldb' | Should Be $false
    }

    It 'distingue mayusculas ("cache" no es una cache de Chromium)' {
        @($encontradas | Where-Object { $_ -ceq 'cache' }).Count | Should Be 0
    }

    It 'no repite carpetas que ya estan dentro de otra encontrada' {
        $encontradas -contains 'Cache_Data' | Should Be $false
        $encontradas.Count | Should Be 4
    }
}

Describe 'Format-Tamano' {
    It 'muestra MB hasta 999 MB y GB desde 1000 MB' {
        Format-Tamano 500MB | Should Be '500 MB'
        Format-Tamano 999MB | Should Be '999 MB'
        Format-Tamano 1000MB | Should Match '^0[.,]98 GB$'
        Format-Tamano 3.1GB | Should Match '^3[.,]10 GB$'
    }
    It '-Detalle (log): MB con 2 decimales en la cultura del equipo, GB desde 1000 MB (caso del 06/12/2026)' {
        $sep = [Globalization.CultureInfo]::CurrentCulture.NumberFormat.NumberDecimalSeparator
        Format-Tamano (69.93 * 1MB) -Detalle | Should Be "69${sep}93 MB"
        Format-Tamano 0 -Detalle | Should Be "0${sep}00 MB"
        Format-Tamano (1452.39 * 1MB) -Detalle | Should Be "1${sep}42 GB"
    }
}

Describe 'Get-ExtensionesObsoletas (paso 4)' {
    It 'devuelve solo las carpetas marcadas en .obsolete que existen' {
        $ext = "$TestDrive\extensiones"
        New-ArchivoPrueba "$ext\pub.ext-1.0.0\package.json" 10
        New-ArchivoPrueba "$ext\pub.ext-1.1.0\package.json" 10
        Set-Content "$ext\.obsolete" '{"pub.ext-1.0.0":true,"pub.borrada-0.1.0":true}'
        $r = @(Get-ExtensionesObsoletas $ext)
        $r.Count | Should Be 1
        $r[0] | Should Be "$ext\pub.ext-1.0.0"
    }
    It 'sin .obsolete no devuelve nada' {
        @(Get-ExtensionesObsoletas "$TestDrive\no-existe").Count | Should Be 0
    }
}

Describe 'Get-NavegadoresPlaywrightSinUso (paso 6)' {
    # Cache de Playwright de prueba: navegadores, y un .links por instalacion apuntando a su playwright-core
    function New-InstalacionPlaywright($cache, $nombre, $json) {
        $core = "$TestDrive\proyectos\$nombre\playwright-core"
        New-Item -ItemType Directory -Force $core, "$cache\.links" | Out-Null
        if ($json) { Set-Content "$core\browsers.json" $json }
        Set-Content "$cache\.links\$nombre" $core
        return $core
    }
    $json1248 = '{"browsers":[{"name":"chromium","revision":"1248"},{"name":"ffmpeg","revision":"1013"}]}'

    It 'ofrece solo lo que no usa ninguna instalacion existente' {
        $cache = "$TestDrive\pw1"
        foreach ($n in 'chromium-1200', 'chromium-1248', 'ffmpeg-1013', 'firefox-1500') { New-ArchivoPrueba "$cache\$n\a.bin" 1000 }
        New-InstalacionPlaywright $cache 'actual' $json1248 | Out-Null
        $borrado = New-InstalacionPlaywright $cache 'borrado' '{"browsers":[{"name":"firefox","revision":"1500"}]}'
        Remove-Item $borrado -Recurse -Force
        $r = @(Get-NavegadoresPlaywrightSinUso $cache)
        ($r.Nombre | Sort-Object) -join ',' | Should Be 'chromium-1200,firefox-1500'
        $r[0].Bytes | Should Be 1000
    }

    It 'si no puede leer lo que usa una instalacion existente, no ofrece nada' {
        $cache = "$TestDrive\pw2"
        New-ArchivoPrueba "$cache\chromium-1200\a.bin" 1000
        New-InstalacionPlaywright $cache 'sinjson' $null | Out-Null
        @(Get-NavegadoresPlaywrightSinUso $cache).Count | Should Be 0
    }
}

Describe 'Find-NodeModulesViejos (paso 6)' {
    $raiz = "$TestDrive\usuario"
    New-ArchivoPrueba "$raiz\proyectos\viejo\package.json" 10 -horasAtras (24 * 200)
    New-ArchivoPrueba "$raiz\proyectos\viejo\src\index.js" 10 -horasAtras (24 * 200)
    New-ArchivoPrueba "$raiz\proyectos\viejo\node_modules\lib\a.js" 3000 -horasAtras 1
    New-ArchivoPrueba "$raiz\proyectos\viejo\node_modules\lib\node_modules\b.js" 1000 -horasAtras 1
    New-ArchivoPrueba "$raiz\proyectos\nuevo\package.json" 10 -horasAtras (24 * 200)
    New-ArchivoPrueba "$raiz\proyectos\nuevo\src\index.js" 10 -horasAtras 24
    New-ArchivoPrueba "$raiz\proyectos\nuevo\node_modules\lib\a.js" 5000 -horasAtras 1
    New-ArchivoPrueba "$raiz\AppData\app\node_modules\x.js" 9000 -horasAtras (24 * 200)
    New-ArchivoPrueba "$raiz\.oculta\p\node_modules\x.js" 9000 -horasAtras (24 * 200)
    $r = Find-NodeModulesViejos $raiz 90

    It 'encuentra el proyecto sin cambios (aunque node_modules sea reciente) y no el que se edito' {
        $r.Proyectos.Count | Should Be 1
        $r.Proyectos[0].Proyecto | Should Be "$raiz\proyectos\viejo"
        $r.Proyectos[0].Bytes | Should Be 4000
        $r.Incompleto | Should Be $false
    }

    It 'con tiempo maximo 0 devuelve lo que tenga y dice que quedo incompleta' {
        (Find-NodeModulesViejos $raiz 90 5 0).Incompleto | Should Be $true
    }
}

Describe 'Invoke-LimpiezaComando (paso 6)' {
    # En lugar de un programa real (composer, go...), una funcion que borra un archivo de la carpeta de prueba
    function Remove-CachePrueba { Remove-Item "$TestDrive\cachecmd\a.bin" }

    It 'mide lo liberado por lo que achico la carpeta' {
        New-ArchivoPrueba "$TestDrive\cachecmd\a.bin" 2MB
        New-ArchivoPrueba "$TestDrive\cachecmd\b.bin" 1MB
        Invoke-LimpiezaComando 'prueba' "$TestDrive\cachecmd" 'Remove-CachePrueba' @() | Should Be 2
        Test-Path "$TestDrive\cachecmd\b.bin" | Should Be $true
    }
}

# Ficha $I de la papelera (formato de Windows 10+): version 2, tamano, fecha del borrado y ruta original
function New-FichaPapelera($rutaOriginal, $bytes, $fechaBorrado) {
    $ms = New-Object IO.MemoryStream
    $w = New-Object IO.BinaryWriter $ms
    $w.Write([int64]2)
    $w.Write([int64]$bytes)
    $w.Write([int64]$fechaBorrado.ToFileTime())
    $w.Write([int32]($rutaOriginal.Length + 1))
    $w.Write([Text.Encoding]::Unicode.GetBytes($rutaOriginal + [char]0))
    $w.Flush()
    return , $ms.ToArray()
}

# Un elemento de la papelera: la ficha $I<id> y el contenido $R<id> (archivo, o carpeta con -Carpeta)
function New-ElementoPapelera($carpeta, $id, $nombre, $bytes, $diasAtras, [switch]$EsCarpeta, [switch]$SinContenido) {
    New-Item -ItemType Directory -Force $carpeta | Out-Null
    [IO.File]::WriteAllBytes("$carpeta\`$I$id", (New-FichaPapelera "C:\Usuario\$nombre" $bytes (Get-Date).AddDays(-$diasAtras)))
    if ($SinContenido) { return }
    if ($EsCarpeta) { New-ArchivoPrueba "$carpeta\`$R$id\dentro\a.bin" $bytes }
    else { [IO.File]::WriteAllBytes("$carpeta\`$R$id", (New-Object byte[] $bytes)) }
}

Describe 'Papelera (paso 1)' {
    $pap = "$TestDrive\papelera"
    New-ElementoPapelera $pap 'AAA111.zip' 'viejo.zip' 2MB 40
    New-ElementoPapelera $pap 'BBB222' 'carpeta-vieja' 1MB 35 -EsCarpeta
    New-ElementoPapelera $pap 'CCC333.iso' 'reciente.iso' 3MB 5

    It 'solo lista lo borrado hace mas de los dias indicados, del mas grande al mas chico' {
        $viejos = @(Get-PapeleraVieja @($pap) 30)
        $viejos.Count | Should Be 2
        $viejos[0].Nombre | Should Be 'viejo.zip'
        $viejos[1].Nombre | Should Be 'carpeta-vieja'
        $viejos[0].Bytes | Should Be 2MB
    }

    It 'borra lo viejo (contenido y ficha), conserva lo reciente y devuelve los MB liberados' {
        $liberado = Remove-ElementosPapelera @(Get-PapeleraVieja @($pap) 30)
        $liberado | Should Be 3
        Test-Path -LiteralPath "$pap\`$RAAA111.zip" | Should Be $false
        Test-Path -LiteralPath "$pap\`$IAAA111.zip" | Should Be $false
        Test-Path -LiteralPath "$pap\`$RBBB222" | Should Be $false
        Test-Path -LiteralPath "$pap\`$RCCC333.iso" | Should Be $true
        Test-Path -LiteralPath "$pap\`$ICCC333.iso" | Should Be $true
    }

    It 'una ficha sin contenido cuenta 0 bytes (no lo que dice la ficha) y se quita igual' {
        New-ElementoPapelera "$TestDrive\huerfana" 'DDD444.txt' 'huerfano.txt' 5MB 60 -SinContenido
        $huerfanas = @(Get-PapeleraVieja @("$TestDrive\huerfana") 30)
        $huerfanas.Count | Should Be 1
        $huerfanas[0].Bytes | Should Be 0
        $huerfanas[0].SinContenido | Should Be $true
        @(Get-PapeleraVieja @($pap) 30 | Where-Object SinContenido).Count | Should Be 0
        Remove-ElementosPapelera $huerfanas | Should Be 0
        Test-Path -LiteralPath "$TestDrive\huerfana\`$IDDD444.txt" | Should Be $false
    }

    It 'no falla con una ficha danada' {
        New-Item -ItemType Directory -Force "$TestDrive\danada" | Out-Null
        [IO.File]::WriteAllBytes("$TestDrive\danada\`$IEEE555", [byte[]](1, 2, 3))
        @(Get-PapeleraVieja @("$TestDrive\danada") 30).Count | Should Be 0
    }
}
