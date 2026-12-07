# ATRIL V4.1 — Informe (lector, transiciones, orientación, afinador, auditoría)

> **Estado de verificación (léelo primero).** Aquí no hay Xcode, Swift ni simulador ni iPad.
> **El proyecto NO se ha compilado, los tests NO se han ejecutado y nada se ha probado en un dispositivo.**
> Las pruebas obligatorias de tu lista que dependen del dispositivo (navegar varios minutos, girar el iPad, afinar con un bajo real, etc.)
> **no se han podido hacer**; la sección 7 dice exactamente qué se verificó y cómo. Compila (⌘B) y ejecuta los tests (⌘U) antes de nada.

## 1. Bloqueos y cierres del lector — causa

No pude reproducir el fallo; la causa sale de leer el código real (V4 inicial). Hay tres defectos que se combinan al pulsar rápido:

1. **Una carga de render por pulsación, sin cancelar.** Cada avance creaba una página nueva que pedía un bitmap completo (~13 MB una hoja A4 a pantalla de iPad) a una cola serie, y además lanzaba precarga de las dos páginas vecinas. N pulsaciones = hasta 3·N renders en cola, todos ejecutándose aunque la página ya no se viese: la cola se atasca (congelación) y la memoria sube hasta que iOS cierra la app.
2. **`setViewControllers` llamado con una animación de `UIPageViewController` aún en curso.** Es una causa conocida de estados inconsistentes y bloqueos del paginador.
3. **Sin control de orden:** una carga lenta podía terminar después de otra posterior y quedar mostrada.

**Solución (no es un límite de clics):**
- Nuevo `ReaderNavigationState` («gana la última petición»): cada pulsación mueve el destino al instante y sube una *generación*; un resultado solo se muestra si su generación sigue siendo la más reciente. Los toques en primera/última página no hacen nada.
- `RenderTicket`: el trabajo de render cancelado **no llega a empezar** y su resultado nunca se entrega. Solo hay una carga viva, como mucho una precarga (en el sentido del recorrido, tras 0.35 s de inactividad) y una re-renderización tras girar.
- Se eliminó `UIPageViewController`: ahora hay **dos vistas de página reutilizables** durante toda la sesión (cero controladores creados por página, sin ciclos de retención: todos los cierres usan `[weak self]`).
- La página que sale libera su bitmap; ante aviso de memoria se descarta lo no visible. Los PDF abiertos se cachean (máx. 2), la caché de imágenes está limitada a 64 MB.

## 2. Transiciones
Fundido cruzado de 0.16 s (solo `alpha`, barato en el A8X). La página actual **permanece intacta en pantalla hasta que la siguiente ya tiene el bitmap decodificado**: no hay pantalla negra ni imagen a medias. Si llega otra petición durante un fundido, este se completa al instante (de forma idempotente) y empieza el siguiente: nunca se solapan dos transiciones. Funciona igual avanzando y retrocediendo. Se parte de la página ajustada a pantalla (el zoom se restablece al cambiar de página); al rotar se mantiene la imagen visible y se sustituye por una nítida sin salto.

## 3. Orientación
- **Vertical:** zonas laterales (toque) **y** deslizamiento (izquierda = siguiente, derecha = anterior).
- **Horizontal:** solo las zonas laterales; los `UISwipeGestureRecognizer` quedan con `isEnabled = false` (desactivación real, no solo visual). Al volver a vertical se reactivan solos. También se desactivan mientras la página está ampliada.
- La orientación se deduce del **tamaño real del layout** (ancho > alto), no del acelerómetro, así que no hay parpadeos con el iPad plano ni se reinicia el lector. En horizontal las zonas laterales miden como máximo 260 pt.
- Nota: en V4 los "botones laterales" son **zonas táctiles invisibles** (así lo pediste en la primera ronda). Si prefieres botones visibles, dímelo.

## 4. Afinador
Análisis del código: el detector (MPM) con señal limpia es estable —simulé el flujo ventana→detector con plucks tipo Karplus-Strong de E1, A1, D2, G2 y la desviación típica fue ≤0.2 cents—. La inestabilidad real viene de **tramas ruidosas, ataque de la púa y decaimiento**, que el seguimiento anterior dejaba pasar. Mejoras:
- **Claridad y nivel viajan al seguimiento:** las tramas con claridad < 0.88 no mueven la lectura; para empezar a seguir una nota se exige ≥ 0.90.
- **Filtro de ataque:** un salto de nivel > 2.2× (golpe de púa, inarmónico) descarta 2 tramas.
- **Mediana de 3 tramas** antes del filtro adaptativo (elimina picos de una sola trama); filtro 1€ con mínimo 1.0 Hz y beta 0.05.
- **Cambio de nota con histéresis ampliada** (+15 cents sobre el límite de ±50) **y** 3 tramas consecutivas: no parpadea entre dos notas.
- **Puerta de ruido adaptativa:** sigue el ruido de fondo de la sala (≥0.004, hasta 0.02 RMS).
- **Dígito de cents estable:** solo cambia si el valor se mueve más de 0.75 cents.
- Se mantienen: cromático, guitarra y bajo, 440/432 Hz, cents, nota, cuerda fijada.

Resultados de simulación (Python, mismo algoritmo, flujo de tramas con ruido gaussiano 2 cents, 6 % de valores atípicos de 20–60 cents, 2 % de saltos de octava, tramas débiles y ataque):

| | seguimiento anterior | nuevo |
|---|---|---|
| Desv. típica en nota estable | 5.6 cents (picos de 32) | **1.1 cents (picos de 2.5)** |
| Parpadeos de nota en el límite (48 cents, 20 pruebas) | — | **0** |
| Tiempo de respuesta a un salto de 20 cents | 0.09 s | 0.09 s |

**Bajo de 4 cuerdas** (E1 41.2 Hz, A1 55, D2 73.4, G2 98): detectadas con la nota correcta en modo libre y con cuerda fijada, con A4 = 440 y 432 Hz (0 fallos de octava). Las desviaciones de −0.8 a −1.9 cents que muestra la simulación son del propio sintetizador (retardo de 0.5 muestras), no del detector. **No probado con un bajo real.**

## 5. Auditoría general (hallazgos)
- **Pérdida de datos corregida:** `restoreBackupZip(replaceAll:)` borraba los archivos antiguos *antes* de comprobar que los nuevos se guardaban y la base se reemplazaba; un fallo intermedio dejaba notas sin adjuntos. Ahora: se escriben los archivos nuevos → se reemplaza la base en transacción → solo entonces se borran los antiguos no referenciados.
- `replaceAllNotes` no comprobaba el resultado de `COMMIT`; ahora un fallo hace `ROLLBACK` y propaga el error.
- **Configuración de CodeMagic:** el ZIP no contiene `codemagic.yaml` (si lo usas está en tu repositorio o en la interfaz web), así que **no pude revisarlo**. Sí detecté que el proyecto **no tenía esquema compartido**; añadí `xcshareddata/xcschemes/ATRIL.xcscheme` (app + tests), necesario para `xcodebuild -scheme ATRIL` en CI. Deployment target 15.0, Swift 5.0, sin dependencias externas.
- Todos los archivos `.swift` están registrados en `project.pbxproj` (verificado por script).
- Pendiente de baja prioridad: el fallback `try!` en `AtrilRepository.init` (solo si fallan a la vez Documents y temporal).
- No se hicieron refactorizaciones de las pantallas que no se tocaron (lista de notas, copias de seguridad, metrónomo UI) para no arriesgar lo que ya funciona.

## 6. Archivos
**Nuevos:** `Logic/ReaderNavigation.swift`, `UI/Reader/ReaderPagerView.swift`, `ATRIL.xcodeproj/xcshareddata/xcschemes/ATRIL.xcscheme`.
**Modificados:** `UI/Reader/FastSheetReaderViewController.swift` (reescritura de navegación), `Storage/AtrilRepository.swift`, `Storage/AtrilSQLiteStore.swift`, `Logic/TunerTracker.swift`, `Logic/PitchDetector.swift`, `Audio/TunerAudioEngine.swift`, `UI/Tuner/TunerViewController.swift`, `ATRILTests/AtrilCoreTests.swift`, `project.pbxproj`.

## 7. Pruebas
**Ejecutadas (fuera de Xcode):** simulaciones Python del detector con plucks de bajo y del seguimiento (tabla de arriba); balance de llaves/paréntesis de todos los `.swift`; XML válido del esquema; registro de archivos en `project.pbxproj`; ningún resto de `UIPageViewController`.

**Escritas, NO ejecutadas** (`AtrilCoreTests`): navegación rápida con límites (50 pulsaciones → solo cambios reales), rechazo de cargas obsoletas fuera de orden, activación del deslizamiento por orientación y zoom, cancelación de tickets, seguimiento ante tramas débiles/ataques/límite entre notas, y las anteriores (cents/MIDI, detector, reordenamiento, persistencia SQLite del orden).

**NO realizadas (requieren iPad o simulador):** navegar rápido durante minutos, comprobar ausencia de pantalla negra/mezcla de imágenes en pantalla, giro del iPad y comportamiento real de gestos, afinar con un bajo real, notas/PDF/metrónomo/copias en ejecución.

## 8. Limitaciones
- Todo lo anterior sin compilar ni ejecutar; la causa del cierre es un diagnóstico por lectura de código, no una reproducción.
- La sensibilidad del afinador (umbrales de claridad 0.88/0.90, puerta de ruido) puede necesitar ajuste con el micrófono real del iPad.
- Cuerdas con inarmonicidad pueden dar una lectura 1–2 cents alta.
- Al cambiar de página el zoom vuelve a «ajustado a pantalla».
- `UISwipeGestureRecognizer` es discreto (no arrastra la página con el dedo): el cambio es el fundido, como pediste.
