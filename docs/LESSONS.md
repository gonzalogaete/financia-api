# LESSONS.md — Registro de errores y lecciones

Este archivo solo crece; las entradas existentes no se editan. Antes de trabajar en un área, se leen sus entradas.

Formato:
```
### L-NNN — Título
- Fecha:
- Área:
- Síntoma:
- Causa:
- Solución:
- Regla going forward:
```

---

### L-001 — Herramientas recién instaladas "no se reconocen" en la terminal de VS Code
- **Fecha:** 2026-10-07
- **Área:** entorno local (Windows)
- **Síntoma:** después de `winget install GitHub.cli OpenJS.NodeJS.LTS`, PowerShell responde que `gh` no se reconoce como comando.
- **Causa:** las terminales de VS Code heredan el `PATH` del proceso de VS Code, que se leyó al abrirlo. Los binarios sí estaban instalados (`C:\Program Files\GitHub CLI\gh.exe`, `C:\Program Files\nodejs\node.exe`) y el PATH del registro ya los incluía.
- **Solución:** cerrar VS Code por completo (todas sus ventanas) y volver a abrirlo. Alternativa temporal en la terminal actual:
  `$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')`
- **Regla going forward:** tras instalar cualquier CLI en Windows, refrescar el PATH o reiniciar VS Code antes de diagnosticar "comando no encontrado". Verificar primero con `Test-Path` si el binario existe.

### L-002 — El agente sobrescribió un `.gitignore` existente que no había visto
- **Fecha:** 2026-10-07
- **Área:** archivos del repo / proceso del agente
- **Síntoma:** al crear `financia/.gitignore`, se reemplazó uno existente que contenía `.env` y `.claude`.
- **Causa:** el listado inicial (glob `**/*`) no mostraba los archivos ocultos (dotfiles), así que el agente asumió que el `.gitignore` no existía.
- **Solución:** se recuperó el contenido original desde el historial local de VS Code (`%APPDATA%\Code\User\History`) y se fusionó con el nuevo.
- **Regla going forward:** antes de crear archivos en la raíz o en carpetas con dotfiles, listar con `Get-ChildItem -Force` (o `ls -la`). Si el archivo existe, leerlo y fusionar, nunca reemplazar.

### L-003 — Mensajes de commit con comillas dobles se rompen en PowerShell 5.1
- **Fecha:** 2026-10-08
- **Área:** git / Windows
- **Síntoma:** `git commit -m @'…'@` con comillas dobles dentro del texto dio `error: pathspec 'para' did not match any file(s)` y el commit no se hizo.
- **Causa:** Windows PowerShell 5.1 no escapa las comillas dobles internas al pasar argumentos a ejecutables nativos, así que git recibe el mensaje partido en varios argumentos.
- **Solución:** escribir el mensaje en un archivo temporal (en el scratchpad) y usar `git commit -F <archivo>`.
- **Regla going forward:** en este entorno, los commits siempre se hacen con `git commit -F`. Nunca con `-m` si el mensaje tiene comillas.

### L-004 — El push de workflows de GitHub Actions requiere el scope `workflow` en `gh`
- **Fecha:** 2026-10-08
- **Área:** GitHub / CI
- **Síntoma:** `! [remote rejected] … refusing to allow an OAuth App to create or update workflow .github/workflows/ci.yml without workflow scope`. Además, un `git push -q … | Out-Null` ocultó el error y el agente creyó que el push había funcionado.
- **Causa:** `gh auth login` no pide el scope `workflow` por defecto (solo `repo`, `read:org`, `gist`, `admin:public_key`).
- **Solución:** Gonzalo ejecuta `gh auth refresh -h github.com -s workflow`.
- **Regla going forward:** (1) nunca silenciar la salida de `git push`, y verificar con `git ls-remote` después de pushear; (2) en un equipo nuevo, hacer el login con `gh auth login -s workflow`.

### L-005 — `.env` sin salto de línea final y con valores entre comillas
- **Fecha:** 2026-10-08
- **Área:** configuración local / scripts
- **Síntoma:** (1) al agregar `SUPABASE_DB_PASSWORD_DEV` con `Add-Content`, la variable quedó pegada al final de la línea `CMF_API_KEY=…`; (2) después, la API de la CMF respondía HTTP 421 al usar la key leída del `.env`.
- **Causa:** (1) el `.env` original no terminaba en `\n`; (2) el valor estaba entre comillas dobles (`CMF_API_KEY="…"`) y el script no las quitaba. La CMF responde **421** ante una key inválida, lo que despistaba (parecía un error del servidor).
- **Solución:** se separó la línea con un regex y se quitaron las comillas al leer. Se verificó contra la API (200 OK) y contrastándola con una key inválida a propósito (421).
- **Regla going forward:** (1) antes de agregar líneas a un archivo, asegurar que termine en salto de línea; (2) leer el `.env` con semántica dotenv (quitar comillas) o usar `--env-file` de las herramientas; (3) al validar una key de la CMF, un 421 significa "key inválida".

### L-006 — Un chequeo de secretos que no bloquea no sirve
- **Fecha:** 2026-10-08
- **Área:** git / proceso del agente
- **Síntoma:** antes del commit de Finan-007, el chequeo de patrones de secretos reportó 4 coincidencias, pero el script siguió y commiteó y pusheó igual.
- **Causa:** el chequeo solo imprimía un conteo; no estaba encadenado para cortar el flujo.
- **Resultado:** eran falsos positivos (documentación y el literal `'sb_secret_x'` de un test). Se verificó, variable por variable, que ningún valor secreto del `.env` está en el repo.
- **Regla going forward:** el chequeo de secretos va **antes** y **separado** del commit. Si encuentra algo, se revisa y recién después se commitea. A futuro: hook pre-commit con detección de secretos (por ejemplo gitleaks) y un job de CI equivalente.

### L-007 — `supabase projects api-keys` enmascara la secret key y Node aborta en Windows con `process.exit`
- **Fecha:** 2026-10-08
- **Área:** Supabase CLI / scripts Node
- **Síntoma:** (1) el Auth Admin API respondió 401 con la secret key obtenida del CLI; (2) al terminar, Node abortó con `Assertion failed: !(handle->flags & UV_HANDLE_CLOSING)`.
- **Causa:** (1) sin `--reveal`, el CLI devuelve las secret keys enmascaradas (`sb_secret_XXXXX•••`); (2) llamar `process.exit()` mientras se cierran sockets de `fetch` dispara un bug de libuv en Windows.
- **Solución:** usar `--reveal` y mantener la key solo en variables de entorno del proceso (nunca impresa ni en archivos); en scripts, usar `process.exitCode = n` en vez de `process.exit(n)`.
- **Regla going forward:** igual a la solución. Además, un prefijo visible de la máscara no es una filtración.

### L-008 — Secret de GitHub "presente" pero vacío
- **Fecha:** 2026-10-08
- **Área:** CI / GitHub Actions
- **Síntoma:** el job `deploy` falló con *"In a non-interactive environment, it's necessary to set a CLOUDFLARE_API_TOKEN"*, aunque `gh secret list` mostraba el secret.
- **Causa:** el secret se había guardado sin valor, probablemente al pegarlo en el prompt interactivo de `gh secret set`. GitHub no muestra los valores, así que la lista no lo delata.
- **Solución:** recargarlo desde `.env` por stdin (`$tok | gh secret set NOMBRE -R repo`) y relanzar el job con `gh run rerun <id> --failed`.
- **Regla going forward:** los secrets los carga el agente desde `.env` por stdin (nunca como argumento ni impresos). Después de cargar uno nuevo, validar con un run real del job que lo usa.

### L-009 — `Set-Content -Encoding utf8` agrega un BOM al mensaje de commit
- **Fecha:** 2026-10-08
- **Área:** git / Windows
- **Síntoma:** el commit `9384dbe` (Finan-012) quedó con un carácter invisible (BOM, U+FEFF) al inicio del asunto.
- **Causa:** en Windows PowerShell 5.1, `Set-Content -Encoding utf8` y `Out-File -Encoding utf8` escriben UTF-8 **con** BOM, y `git commit -F` lo copia tal cual.
- **Solución:** no se reescribió la historia (ya estaba pusheado; es cosmético).
- **Regla going forward:** el archivo del mensaje de commit se escribe con la herramienta Write del agente o con `[IO.File]::WriteAllText(ruta, texto, [Text.UTF8Encoding]::new($false))`. Nunca con `Set-Content`/`Out-File`.

### L-010 — El PM olvidó lecciones ya registradas al coordinar agentes
- **Fecha:** 2026-10-10
- **Área:** proceso del PM / agentes
- **Síntoma:** se volvió a silenciar `git push` (`-q`, `2>$null`) pese a L-004, y los `CLAUDE.md` de los agentes no les pedían leer `LESSONS.md` ni `HOW_WE_WORK.md`.
- **Causa:** al dividir en repos (D-029) las lecciones quedaron solo en `financia-api/docs` y nadie las tenía en su lista de lectura.
- **Solución:** `HOW_WE_WORK.md` copiado en ambos repos; los `CLAUDE.md` de los dos agentes exigen leer `LESSONS.md` y `HOW_WE_WORK.md` antes de cada tarea.
- **Regla going forward:** el PM relee `LESSONS.md` antes de cada tanda de trabajo, y cada issue nuevo recuerda las lecciones de su área.

### L-011 — Exceso de tests automáticos
- **Fecha:** 2026-10-10
- **Área:** tests / agentes
- **Síntoma:** los agentes escribían entre 40 y 100 tests por ticket, con costo de tiempo y de uso, repitiendo el flujo normal.
- **Causa:** no había un límite explícito; la regla "testear antes de commitear" se interpretó como cobertura exhaustiva.
- **Solución:** límite de 20 tests por ticket (ver REGLAS).
- **Regla going forward:** máximo 20 tests, representativos y de casos borde. La mayor parte del testeo la hace Gonzalo como QA.

### L-012 — La secret key falla desde PowerShell y el plan Free no deja cambiar plantillas
- **Fecha:** 2026-10-13
- **Área:** Supabase / scripts
- **Síntoma:** (1) `Invoke-RestMethod` con la secret key respondió "Forbidden use of secret API key in browser"; (2) `config push` falló con "Email template modification is not available for free tier projects using the default email provider".
- **Causa:** (1) Supabase rechaza la secret key si el user-agent parece de navegador, y el de PowerShell incluye "Mozilla". La key no quedó expuesta: la petición no salió del equipo con otro destino. (2) Restricción del plan Free sin SMTP propio.
- **Solución:** (1) usar Node (`fetch`) o curl para llamadas con la secret key; (2) dejar las plantillas comentadas en `config.toml` hasta tener SMTP.
- **Regla going forward:** llamadas con la secret key, siempre desde Node o curl. Las plantillas de correo dependen de configurar SMTP.

---

## Observaciones de seguridad (SEC)

### SEC-001 — El administrador tiene acceso técnico a los datos de todos los hogares
- **Estado:** Aceptado (etapa familiar). Revisar antes de cualquier apertura pública (D-014).
- **Detalle:** con acceso al panel de Supabase o a la secret key se leen todas las filas, porque la RLS no aplica al rol de servicio.
- **Mitigación actual:** transparencia con los usuarios; la secret key solo en Edge Functions y secrets de CI; 2FA obligatorio en GitHub, Supabase, GCP y Cloudflare.
- **Mitigación futura:** cumplimiento de la Ley 21.719, cifrado en el cliente de los campos de texto libre (descripciones, notas) y registro de accesos administrativos.


## REGLAS
- **REDUCCIÓN DE TOKENS**: No debes hacer test de los cambios, el tope son 20 test. Y deben ser representativos y posibles casos bordes. La mayor parte del testeo la hace Gonzalo (QA).
- **Antes de cada tarea**, los agentes leen este archivo y `HOW_WE_WORK.md`.

### L-013 — Edge headless no baja de unos 500 px de ancho: las capturas "a 360 px" mienten
- **Fecha:** 2026-10-19
- **Área:** QA visual / responsive
- **Síntoma:** con `msedge --headless --window-size=360,…`, todas las pantallas salían cortadas a la derecha, hasta la barra inferior fija. Parecía un desborde general de la app.
- **Causa:** la ventana headless tiene un ancho mínimo. El viewport real era más ancho y la captura se recortaba a 360 px.
- **Solución:** cargar la app dentro de un `<iframe>` de exactamente 360 px (página local `app/public/__qa/frame.html`, ignorada por git). La sesión de QA es un usuario temporal de dev, creado y borrado con el script `qa-visual`.
- **Regla going forward:** para revisar el celular, capturar siempre dentro del iframe de 360 px, nunca con `--window-size` angosto.

### L-014 — Borrar un espacio en cascada choca con el trigger de apartados
- **Fecha:** 2026-10-19
- **Área:** base de datos / limpieza administrativa
- **Síntoma:** `DELETE` de un `households` con metas y apartados en una cuenta respondió 403 "La meta no existe".
- **Causa:** al borrar en cascada, `goal_contributions.account_id` pasa a null (UPDATE), y su trigger valida una meta que la misma cascada ya borró.
- **Solución:** borrar primero los `goal_contributions` de las metas del espacio y después el espacio. La app no se ve afectada, porque nunca borra espacios físicamente (usa borrado lógico).
- **Regla going forward:** en scripts de limpieza, borrar los apartados antes que el espacio.
