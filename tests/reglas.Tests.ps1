# Guardas de "Lo que NO hace" (CLAUDE.md 2.2 y 6): falla si el codigo vuelve a usar un comando que
# se rechazo a proposito. Se revisa el codigo sin comentarios (los comentarios si pueden nombrarlos
# para explicar por que no se usan). Si una regla cambia porque el usuario lo pidio, se cambia aqui.

. (Join-Path $PSScriptRoot 'cargar.ps1')

# Codigo de un .ps1 sin comentarios, sin comillas y sin comas: @('volume', 'prune') queda "volume prune"
function Get-CodigoSinComentarios($ruta) {
    $tokens = $null
    [Management.Automation.Language.Parser]::ParseFile($ruta, [ref]$tokens, [ref]$null) | Out-Null
    $texto = [IO.File]::ReadAllText($ruta)
    $partes = New-Object Text.StringBuilder
    $desde = 0
    foreach ($t in $tokens | Where-Object { $_.Kind -eq 'Comment' }) {
        [void]$partes.Append($texto.Substring($desde, $t.Extent.StartOffset - $desde))
        $desde = $t.Extent.EndOffset
    }
    [void]$partes.Append($texto.Substring($desde))
    return ($partes.ToString() -replace '[''"]', '' -replace '\s*,\s*', ' ')
}

$archivos = @(Join-Path $script:raizProyecto 'limpiar.ps1') + @(Get-ChildItem (Join-Path $script:raizProyecto 'lib') -Filter *.ps1 | ForEach-Object FullName)
$codigo = ($archivos | ForEach-Object { Get-CodigoSinComentarios $_ }) -join "`n"

Describe 'Lo que el script no hace (CLAUDE.md 2.2)' {
    $prohibidos = @(
        @{ Patron = 'volume\s+prune';              Motivo = 'los volumenes de Docker guardan las bases de datos de los proyectos' },
        @{ Patron = 'system\s+prune';              Motivo = 'docker system prune puede borrar volumenes e imagenes en uso' },
        @{ Patron = 'prune\s+(-\w*a\b|--all)';     Motivo = 'las imagenes sin usar se borran solo por nombre y con permiso' },
        @{ Patron = 'full-upgrade|dist-upgrade';   Motivo = 'instalan o quitan paquetes de WSL' },
        @{ Patron = 'autoremove';                  Motivo = 'quita paquetes de WSL de los que pueden depender los proyectos' },
        @{ Patron = 'releaseinfo-change(?!-label)'; Motivo = 'solo se acepta el cambio de etiqueta del repositorio' },
        @{ Patron = 'Device Driver Packages';      Motivo = 'libero 0 MB y trabo el Liberador mas de una hora (24/11/2026)' },
        @{ Patron = 'Windows\\Installer|PatchCache'; Motivo = 'sin esos archivos no se pueden reparar ni desinstalar programas' },
        @{ Patron = 'thumbcache';                  Motivo = 'exige cerrar el Explorador y libera muy poco' },
        @{ Patron = '\bdefrag\b|Optimize-Volume(?![^\r\n]*-ReTrim)'; Motivo = 'en un SSD desfragmentar gasta vida util: solo TRIM' },
        @{ Patron = 'Set-Service|Disable-ScheduledTask'; Motivo = 'no se desactivan servicios ni tareas' },
        @{ Patron = 'Stop-Programa\s+Code\b';      Motivo = 'VS Code puede tener archivos sin guardar' },
        @{ Patron = 'Write-Host[^\r\n]*-NoNewline'; Motivo = 'el transcript de PS 5.1 corta la linea (CLAUDE.md 6.2)' },
        @{ Patron = 'wsl\.exe[^\r\n]*\|\s*Select-Object\s+-First'; Motivo = 'mata wsl.exe y deja la consola en escalera (CLAUDE.md 6.1)' },
        @{ Patron = 'Get-ChildItem[^\r\n|]*-Recurse'; Motivo = 'en PS 5.1 lanza Win32Exception si algo desaparece mientras recorre: usar Get-ContenidoRecursivo (CLAUDE.md 6.1)' },
        @{ Patron = 'Remove-Item[^\r\n]*(Windows\.old|WINDOWS\.~)'; Motivo = 'los restos de actualizacion solo los borra el Liberador de espacio' },
        @{ Patron = 'Clear-RecycleBin|SHEmptyRecycleBin'; Motivo = 'vacian la papelera entera: solo se borra lo de mas de $diasPapelera dias' },
        @{ Patron = 'Remove-Item[^\r\n]*node_modules'; Motivo = 'los node_modules viejos solo se informan: decide el usuario' },
        @{ Patron = '&\s*powercfg(\.exe)?[^\r\n]*\s[/-]h(ibernate)?\b'; Motivo = 'la hibernacion solo se informa: el script no cambia la configuracion de energia' },
        # "Trucos" populares descartados (CLAUDE.md 2.2)
        @{ Patron = 'Prefetch';                    Motivo = 'Windows lo usa para abrir rapido los programas: borrarlo hace el arranque mas lento' },
        @{ Patron = 'flushdns';                    Motivo = 'vaciar la cache DNS no mejora nada' },
        @{ Patron = 'ResetBase';                   Motivo = 'impide desinstalar las actualizaciones ya instaladas' },
        @{ Patron = 'Remove-Item[^\r\n]*\bHK(LM|CU|U|CR|CC):|\breg(\.exe)?\s+delete\b'; Motivo = 'no se limpia el registro' },
        @{ Patron = 'EmptyWorkingSet|EmptyStandbyList|SetProcessWorkingSetSize|ClearStandbyList'; Motivo = 'liberar RAM hace que todo cargue mas lento' },
        @{ Patron = '\bsc(\.exe)?\s+(config|stop|delete)\b'; Motivo = 'no se desactivan servicios (tampoco con sc.exe)' },
        @{ Patron = 'DiagTrack|AllowTelemetry|dmwappushservice'; Motivo = 'no se toca la telemetria: es configuracion de Windows y la decide el usuario' },
        @{ Patron = 'VisualFXSetting|UserPreferencesMask'; Motivo = 'no se cambian los efectos visuales' },
        @{ Patron = 'compactos';                   Motivo = 'Compact OS cambia como se guarda Windows por una ganancia minima' },
        @{ Patron = 'PagingFiles|Win32_PageFileSetting|AutomaticManagedPagefile'; Motivo = 'no se toca el archivo de paginacion' }
    )
    foreach ($p in $prohibidos) {
        It "no usa /$($p.Patron)/: $($p.Motivo)" {
            $encontrado = [regex]::Matches($codigo, $p.Patron) | ForEach-Object { $_.Value }
            $encontrado | Should BeNullOrEmpty
        }
    }
}

Describe 'Tamanos con Format-Tamano (CLAUDE.md 6.3)' {
    It 'solo Format-Tamano arma un texto en MB (en GB desde 1000 MB)' {
        # Las dos de Format-Tamano: con un formato a mano, el 07/12/2026 salia "2,008.64 MB" en el resumen
        @([regex]::Matches($codigo, '\{\d:N\d\} MB')).Count | Should Be 2
    }
}

Describe 'La guarda detecta lo que tiene que detectar' {
    It 'encuentra un comando prohibido en el codigo aunque este armado como lista' {
        $ruta = "TestDrive:\prueba.ps1"
        Set-Content $ruta "# docker volume prune en un comentario no cuenta`n& docker @('volume', 'prune', '-f')"
        $c = Get-CodigoSinComentarios (Resolve-Path $ruta).ProviderPath
        $c | Should Match 'volume\s+prune'
        ($c -split "`n")[0] | Should Not Match 'prune'
    }
}

Describe 'Sin permisos de administrador no se hace nada' {
    $principal = [IO.File]::ReadAllText((Join-Path $script:raizProyecto 'limpiar.ps1'))
    $inicioLog = [regex]::Match($principal, '(?m)^Start-Transcript').Index

    It 'sale antes de empezar el log (asi no reemplaza el de la ejecucion anterior)' {
        $guarda = [regex]::Match($principal, 'if \(-not \$esAdmin\) \{[^}]*\bexit 1\b')
        $guarda.Success | Should Be $true
        ($guarda.Index -lt $inicioLog) | Should Be $true
    }
    It 'no vuelve a tener pasos que solo corren con administrador (ya no hay modo a medias)' {
        $principal | Should Not Match 'if \(\$esAdmin\)'
    }
}

Describe 'Un clic en la ventana no detiene la limpieza (edicion rapida, CLAUDE.md 6.1)' {
    It 'quita la edicion rapida (0x40), marca las opciones extendidas (0x80) y no toca lo demas' {
        Get-ModoSinEdicionRapida 0x1F7 | Should Be 0x1B7
        Get-ModoSinEdicionRapida 0x07 | Should Be 0x87
    }

    $principal = [IO.File]::ReadAllText((Join-Path $script:raizProyecto 'limpiar.ps1'))
    $posicion = { param($patron) [regex]::Match($principal, $patron).Index }

    It 'la apaga antes del recuadro de inicio (un clic mientras se reunen las preguntas tambien la detenia)' {
        $apaga = [regex]::Match($principal, '(?m)^\$modoConsola = Disable-EdicionRapida')
        $apaga.Success | Should Be $true
        ($apaga.Index -lt (& $posicion "(?m)^Write-CajaConsola 'LIMPIEZA DE WINDOWS'")) | Should Be $true
    }
    It 'la devuelve despues del log y antes de esperar el Enter' {
        $devuelve = & $posicion '(?m)^Restore-ModoConsola \$modoConsola'
        ($devuelve -gt (& $posicion '(?m)^Stop-Transcript')) | Should Be $true
        ($devuelve -lt (& $posicion 'ReadKey\(')) | Should Be $true
    }
}
