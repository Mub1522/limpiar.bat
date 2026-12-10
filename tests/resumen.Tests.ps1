# Pruebas de lib\resumen.ps1: que cada bloque escriba en consola y en el correo, y que solo
# AVISO cuente para el asunto del correo.

. (Join-Path $PSScriptRoot 'cargar.ps1')

Describe 'Write-Estado' {
    Mock Out-Resumen { }

    It 'solo AVISO suma al contador del asunto del correo' {
        $script:avisosResumen = 0
        Write-Estado 'OK' 'Disco' 'bien'
        Write-Estado 'INFO' 'Respaldo' 'sin OneDrive'
        Write-Estado 'NA' 'Bateria' 'N/D'
        $script:avisosResumen | Should Be 0
        Write-Estado 'AVISO' 'Espacio' 'queda poco'
        $script:avisosResumen | Should Be 1
    }

    It 'escribe la misma linea en la consola y en el correo' {
        $script:resumenHtml = New-Object Text.StringBuilder
        Write-Estado 'AVISO' 'Windows Update' '2 fallaron'
        Assert-MockCalled Out-Resumen -Scope It -Times 1 -ParameterFilter { $texto -match 'Windows Update' -and $texto -match '2 fallaron' }
        $html = $script:resumenHtml.ToString()
        $html | Should Match 'Windows Update'
        $html | Should Match '2 fallaron'
        $html | Should Match '>AVISO<'
    }

    It 'escapa el texto en el HTML del correo' {
        $script:resumenHtml = New-Object Text.StringBuilder
        Write-Estado 'INFO' 'App <script>' 'a & b'
        $html = $script:resumenHtml.ToString()
        $html | Should Not Match '<script>'
        $html | Should Match '&lt;script&gt;'
        $html | Should Match 'a &amp; b'
    }
}

Describe 'Write-Dato' {
    Mock Out-Resumen { }

    It 'escribe en la consola y en el correo' {
        $script:resumenHtml = New-Object Text.StringBuilder
        Write-Dato 'Liberado' '3.10 GB' Green
        Assert-MockCalled Out-Resumen -Scope It -Times 1 -ParameterFilter { $texto -match 'Liberado \.+ 3\.10 GB' }
        $script:resumenHtml.ToString() | Should Match '3\.10 GB'
    }
}

Describe 'Get-NombresTablaApps' {
    $app = { param($n, $id) [pscustomobject]@{ Nombre = $n; Id = $id } }

    It 'recorta el nombre largo en vez de cambiarlo por el Id' {
        $r = Get-NombresTablaApps @(& $app 'Microsoft Visual Studio Code (User) edicion larga' 'Microsoft.VisualStudioCode'; & $app 'Git' 'Git.Git') 20
        $r[0] | Should Be 'Microsoft Visual...'
        $r[1] | Should Be 'Git'
    }
    It 'usa el Id solo si dos nombres recortados quedan iguales' {
        $r = Get-NombresTablaApps @(& $app 'Microsoft Visual C++ 2013 x64' 'VC2013.x64'; & $app 'Microsoft Visual C++ 2013 x86' 'VC2013.x86') 20
        $r[0] | Should Be 'VC2013.x64'
        $r[1] | Should Be 'VC2013.x86'
    }
}

Describe 'Format-Duracion' {
    It 'minutos por debajo de 1 h y horas con minutos por encima' {
        Format-Duracion 2700 | Should Be '45 min'
        Format-Duracion 12043 | Should Be '3 h 21 min'
        Format-Duracion 10 | Should Be '1 min'
    }
}

Describe 'Test-CambioVisible' {
    It 'oculta lo que no llega a 1 MB (caso del 01/12/2026: "0.00 MB" y "0.09 GB -> 0.09 GB")' {
        Test-CambioVisible 0 | Should Be $false
        Test-CambioVisible 500KB | Should Be $false
        Test-CambioVisible $null | Should Be $false
    }

    It 'muestra desde 1 MB' {
        Test-CambioVisible 1MB | Should Be $true
        Test-CambioVisible 38MB | Should Be $true
    }
}

Describe 'Get-TextoPuntos' {
    It 'muestra el cambio cuando bajan (caso del 28/11/2026: el paso 15 borro un punto viejo)' {
        Get-TextoPuntos @{ PuntosInicio = 5.07GB; PuntosFin = 2.07GB } | Should Match '^5[.,]07 GB -> 2[.,]07 GB$'
    }
    It 'y cuando suben' {
        Get-TextoPuntos @{ PuntosInicio = 0; PuntosFin = 3GB } | Should Match '^0 MB -> 3[.,]00 GB$'
    }
    It 'nada si cambian menos de 100 MB o si no se pudieron medir' {
        Get-TextoPuntos @{ PuntosInicio = 2GB; PuntosFin = 2.05GB } | Should BeNullOrEmpty
        Get-TextoPuntos @{ PuntosInicio = $null; PuntosFin = 2GB } | Should BeNullOrEmpty
    }
}

Describe 'Get-NotaEspacioBaja' {
    It 'no dice nada si el espacio libre no bajo' {
        Get-NotaEspacioBaja @{ LibreInicio = 50GB; LibreFin = 51GB } | Should BeNullOrEmpty
    }
    It 'explica la baja con los puntos de restauracion y las apps actualizadas (caso del 27/11/2026)' {
        $nota = Get-NotaEspacioBaja @{ LibreInicio = 52GB; LibreFin = 46.5GB; PuntosInicio = 0; PuntosFin = 3GB
            AppsActualizadas = @(1..13 | ForEach-Object { [pscustomobject]@{ Nombre = "app$_" } }) }
        $nota | Should Match 'puntos de restauracion crecieron 3[.,]00 GB'
        $nota | Should Match 'se actualizaron 13 app'
        $nota | Should Match '\), se actualizaron 13 app\(s\) y Windows Update pudo'
    }
    It 'une la ultima causa con "y" (caso del 06/12/2026)' {
        $nota = Get-NotaEspacioBaja @{ LibreInicio = 152.1GB; LibreFin = 154.4GB; Total = 4775; PuntosInicio = 11.37GB; PuntosFin = 12.49GB; AppsActualizadas = @() }
        $nota | Should Match '\(vuelve cuando se reemplazan\) y Windows Update pudo descargar archivos\. No es basura'
        $nota | Should Not Match ', Windows Update'
    }
    It 'sin la medida de los puntos (sin permisos) no los nombra' {
        $nota = Get-NotaEspacioBaja @{ LibreInicio = 52GB; LibreFin = 46GB; PuntosInicio = $null; PuntosFin = $null; AppsActualizadas = @() }
        $nota | Should Not Match 'puntos'
        $nota | Should Not Match 'actualizaron'
        $nota | Should Match '^Bajo porque Windows Update pudo descargar archivos\.'
    }
    It 'explica si subio 1 GB o mas por debajo de lo liberado (caso del 04/12/2026)' {
        # 8,13 GB liberados (en MB), los puntos bajaron 1,72 GB y C: solo subio 5,5 GB
        $nota = Get-NotaEspacioBaja @{ LibreInicio = 21.3GB; LibreFin = 26.8GB; Total = 8325; PuntosInicio = 2.70GB; PuntosFin = 0.98GB
            AppsActualizadas = @(1..16 | ForEach-Object { [pscustomobject]@{ Nombre = "app$_" } }) }
        $nota | Should Match '^Subio 4[.,]3\d GB menos de lo esperado \(lo liberado mas lo que bajaron los puntos\) porque'
        $nota | Should Match 'se actualizaron 16 app'
    }
    It 'si los puntos bajaron, no dice "menos de lo liberado" cuando subio mas que lo liberado (caso del 09/12/2026)' {
        # 4,22 GB liberados, los puntos bajaron 2,76 GB y C: subio 5,0 GB
        $nota = Get-NotaEspacioBaja @{ LibreInicio = 195.4GB; LibreFin = 200.4GB; Total = 4322; PuntosInicio = 6.32GB; PuntosFin = 3.56GB
            AppsActualizadas = @(1..3 | ForEach-Object { [pscustomobject]@{ Nombre = "app$_" } }) }
        $nota | Should Match '^Subio 1[.,]9\d GB menos de lo esperado \(lo liberado mas lo que bajaron los puntos\)'
        $nota | Should Not Match 'menos de lo liberado'
    }
    It 'si los puntos no bajaron, compara solo con lo liberado' {
        $nota = Get-NotaEspacioBaja @{ LibreInicio = 20GB; LibreFin = 24GB; Total = 6000; PuntosInicio = 1GB; PuntosFin = 1GB; AppsActualizadas = @() }
        $nota | Should Match '^Subio 1[.,]\d\d GB menos de lo liberado porque'
    }
    It 'no dice nada si subio casi lo liberado' {
        Get-NotaEspacioBaja @{ LibreInicio = 20GB; LibreFin = 27.5GB; Total = 8000; PuntosInicio = 1GB; PuntosFin = 1GB } | Should BeNullOrEmpty
    }
}

Describe 'Get-EstadoSfc' {
    It 'no muestra nada si no se hizo la reparacion' {
        Get-EstadoSfc @{ HizoReparacion = $false; ResultadoSfc = $null } | Should BeNullOrEmpty
    }
    It 'archivos reparados es INFO (caso del 04/12/2026)' {
        $e = Get-EstadoSfc @{ HizoReparacion = $true; ResultadoSfc = 'Reparado' }
        $e.Nivel | Should Be 'INFO'
        $e.Texto | Should Match 'los reparo'
    }
    It 'lo que no pudo reparar o terminar es AVISO; un resultado desconocido, NA' {
        (Get-EstadoSfc @{ HizoReparacion = $true; ResultadoSfc = 'NoReparado' }).Nivel | Should Be 'AVISO'
        (Get-EstadoSfc @{ HizoReparacion = $true; ResultadoSfc = 'NoTermino' }).Nivel | Should Be 'AVISO'
        (Get-EstadoSfc @{ HizoReparacion = $true; ResultadoSfc = $null }).Nivel | Should Be 'NA'
        (Get-EstadoSfc @{ HizoReparacion = $true; ResultadoSfc = 'SinProblemas' }).Nivel | Should Be 'OK'
    }
}

Describe 'Format-Ancho' {
    It 'rellena hasta el ancho' {
        (Format-Ancho 'Git' 10).Length | Should Be 10
    }

    It 'recorta con "..." y deja un espacio antes de la columna siguiente' {
        $t = Format-Ancho 'Microsoft Visual C++ 2015-2022' 12
        $t.Length | Should Be 12
        $t | Should Be 'Microsof... '
    }

    It '-DesdeElFinal conserva el final de una version (caso del 02/12/2026)' {
        $t = Format-Ancho '3.0.2-0ubuntu1.30' 15 -DesdeElFinal
        $t.Length | Should Be 15
        $t | Should Be '...0ubuntu1.30 '
    }

    It '-DesdeElFinal no toca lo que cabe' {
        Format-Ancho '0.23.6' 15 -DesdeElFinal | Should Be '0.23.6         '
    }
}

Describe 'Get-NotaPuntosLimite' {
    It 'explica que Windows borro un punto si falta en la lista (caso del 28/11/2026)' {
        Get-NotaPuntosLimite @{ InstantaneasPorLimite = 1; PuntosQuitadosPorWindows = 1 } | Should Match '^Windows borro 1 punto'
    }
    It 'si la lista de puntos no cambio, dice instantanea y no punto (caso del 05/12/2026)' {
        $nota = Get-NotaPuntosLimite @{ InstantaneasPorLimite = 1; PuntosQuitadosPorWindows = 0 }
        $nota | Should Match '^Windows borro 1 instantanea.*los puntos siguen'
        $nota | Should Not Match 'punto\(s\) viejo'
    }
    It 'nada si no hubo, o si no se pudo leer' {
        Get-NotaPuntosLimite @{ InstantaneasPorLimite = 0 } | Should BeNullOrEmpty
        Get-NotaPuntosLimite @{ InstantaneasPorLimite = $null } | Should BeNullOrEmpty
        Get-NotaPuntosLimite @{ InstantaneasPorLimite = 0; PuntosQuitadosPorWindows = 0 } | Should BeNullOrEmpty
    }
    It 'sin evento volsnap, explica los puntos que Windows quito por su cuenta (caso del 04/12/2026)' {
        Get-NotaPuntosLimite @{ InstantaneasPorLimite = 0; PuntosQuitadosPorWindows = 1 } | Should Match '^Windows quito 1 punto.*por su cuenta'
    }
}

Describe 'Write-Dato' {
    Mock Out-Resumen { }
    It 'recorta en la consola una etiqueta que no deja lugar a los puntos (caso del 04/12/2026)' {
        $script:resumenHtml = New-Object Text.StringBuilder
        Write-Dato 'Wallpaper Engine User Interface' '+5 s' White
        Assert-MockCalled Out-Resumen -Scope It -Times 1 -ParameterFilter { $texto -match '^    Wallpaper Engine User Int\.\.\. \.+ \+5 s$' }
        $script:resumenHtml.ToString() | Should Match 'Wallpaper Engine User Interface'
    }
}

Describe 'Write-Lista' {
    Mock Out-Resumen { }

    It 'recorta las dos columnas en la consola, pero no en el correo' {
        $script:resumenHtml = New-Object Text.StringBuilder
        $largo = 'GoogleChromeAutoLaunch_0123456789ABCDEF0123456789ABCDEF'
        Write-Lista @('Docker Desktop', $largo)
        Assert-MockCalled Out-Resumen -Scope It -Times 1 -ParameterFilter { $texto.Length -le 66 -and $texto -match 'GoogleChromeAuto.*\.\.\.$' }
        $script:resumenHtml.ToString() | Should Match $largo
    }
}

Describe 'Get-EstadoDisco' {
    It 'sano y sin contadores: OK con el estado' {
        $r = Get-EstadoDisco ([pscustomobject]@{ HealthStatus = 'Healthy' }) $null
        $r.Nivel | Should Be 'OK'
        $r.Texto | Should Be 'Healthy'
    }

    It 'avisa con errores de lectura sin corregir' {
        $f = [pscustomobject]@{ Wear = 5; Temperature = 40; PowerOnHours = 1000; ReadErrorsUncorrected = 3 }
        $r = Get-EstadoDisco ([pscustomobject]@{ HealthStatus = 'Healthy' }) $f
        $r.Nivel | Should Be 'AVISO'
        $r.Texto | Should Match 'vida usada 5%'
        $r.Texto | Should Match '3 error'
    }

    It 'avisa si Windows no lo ve sano' {
        (Get-EstadoDisco ([pscustomobject]@{ HealthStatus = 'Warning' }) $null).Nivel | Should Be 'AVISO'
    }
}

Describe 'Get-EstadoVolumen' {
    It 'con espacio y sano: OK' {
        $r = Get-EstadoVolumen ([pscustomobject]@{ Letra = 'D:'; Libre = 500GB; Tamano = 1000GB; Salud = 'Healthy' })
        $r.Nivel | Should Be 'OK'
        $r.Texto | Should Match '50 %'
    }

    It 'poco espacio solo informa (es un disco de datos)' {
        $r = Get-EstadoVolumen ([pscustomobject]@{ Letra = 'D:'; Libre = 50GB; Tamano = 1000GB; Salud = 'Healthy' })
        $r.Nivel | Should Be 'INFO'
        $r.Texto | Should Match 'poco espacio'
    }

    It 'marcada para revisar: AVISO con el comando de su letra' {
        $r = Get-EstadoVolumen ([pscustomobject]@{ Letra = 'E:'; Libre = 500GB; Tamano = 1000GB; Salud = 'Warning' })
        $r.Nivel | Should Be 'AVISO'
        $r.Texto | Should Match 'chkdsk E: /f'
    }
}
