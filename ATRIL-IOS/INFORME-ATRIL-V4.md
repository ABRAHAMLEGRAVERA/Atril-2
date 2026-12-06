# ATRIL V4 — Informe de auditoría y mejoras

> **Estado de verificación (léelo primero).** En este entorno no hay Xcode, Swift ni simulador.
> **El proyecto NO se ha compilado ni se han ejecutado los tests.** Todo el código nuevo está escrito a mano y revisado
> estáticamente. Lo que sí se verificó se detalla en la sección «Pruebas». La primera acción recomendada es abrir
> `ATRIL.xcodeproj`, compilar (⌘B) y ejecutar los tests (⌘U): puede haber algún error de compilación menor que solo el compilador detecta.

## 1. Problemas encontrados

### Afinador
1. **Error de octava sistemático en el YIN antiguo.** Tras elegir el periodo, el código buscaba un mínimo cerca de 2τ y, si
   `CMNDF(2τ) < 0.18`, saltaba a él. En una señal periódica limpia ese valor siempre es bajo, así que muchas notas (>~68 Hz) se
   reportaban **una octava por debajo**.
2. La normalización CMNDF empezaba en `minTau` y no en 1 (no era YIN estándar).
3. **La aguja y la lectura no coincidían:** el texto usaba la mediana de 4 frecuencias, la aguja un suavizado distinto y
   ambos con retardos diferentes. La aguja avanzaba un 28 % por fotograma (dependiente del FPS) y se redibujaba entera con Core Graphics en cada frame.
5. La zona verde del dial (±9 cents) no coincidía con el umbral de «afinado» (±5 cents).
6. Con una cuerda fijada, los cents se calculaban contra ella aunque la frecuencia estuviera a otra octava (aguja clavada en ±50 sin explicación).
7. El tono de referencia terminaba con un pequeño clic, apenas se oía en graves en el altavoz del iPad y el micrófono lo captaba.
8. No se recuperaba el micrófono tras un cambio de ruta de audio (auriculares/Bluetooth) ni una interrupción.

### Lector
- Dos botones flotantes que tapaban la partitura; render de PDF con doble copia de bitmap (`thumbnail` + redibujado) y reapertura del PDF en cada página;
  imagen limitada a 1800 px, borrosa al ampliar; el reader recorría `note.attachments` en vez del orden visual de la nota.

### Metrónomo
- Estado (`isRunning`, `accents`, `bpm`…) escrito en una cola y leído desde el hilo principal sin sincronización (carrera de datos).
- El indicador visual no compensaba la latencia de salida de audio (se adelantaba al sonido, sobre todo con Bluetooth).
- Tap Tempo usaba el reloj de pared (`CFAbsoluteTime`), que puede saltar.
- Cambiar subdivisión reiniciaba el compás en seco; no se recuperaba tras cambios de ruta de audio.

### Editor / datos
- No existía reordenamiento. Se verificó que el orden vive en `blocks_json` y que `attachments_json` conserva el mismo orden (sin cambios de esquema).

## 2. Archivos modificados / nuevos

**Nuevos:** `Logic/PitchDetector.swift`, `Logic/TunerTracker.swift`, `UI/Editor/SheetReorderController.swift` (ya registrados en `project.pbxproj`).

**Modificados:** `Audio/TunerAudioEngine.swift` (reescrito), `UI/Tuner/TunerViewController.swift` (reescrito),
`Logic/MusicStudioMath.swift`, `Models/MusicModels.swift`, `Logic/NoteLogic.swift`, `Audio/MetronomeAudioEngine.swift`,
`Storage/AtrilRepository.swift`, `UI/Reader/FastSheetReaderViewController.swift`, `UI/Editor/NoteEditorViewController.swift`,
`UI/Editor/InlineTextBlockView.swift`, `UI/Main/NotesSplitContainerViewController.swift`, `UI/Theme/AtrilTheme.swift`,
`ATRILTests/AtrilCoreTests.swift`, `Info.plist` (versión 4.0), y `UIButton → AtrilButton` en el resto de pantallas.

## 3. Cómo funciona el nuevo afinador
1. **Detección — McLeod Pitch Method (MPM)** sobre ventana de 4096 muestras, NSDF con `vDSP_dotpr` y sumas prefijas (buffers preasignados).
   Se elige el *primer* pico ≥ 0.93 × el máximo, con interpolación parabólica. No puede subir de octava por un 2.º armónico fuerte ni bajar por múltiplos del periodo.
2. **Banda de búsqueda explícita:** guitarra 60–1100 Hz, bajo 28–420 Hz (incluye B0 de 5 cuerdas); con cuerda fijada, ±7 semitonos alrededor de su objetivo.
3. **Seguimiento (`TunerTracker`):** filtro 1€ en el dominio de cents (suave en reposo, casi sin retardo al girar la clavija), rechazo de valores anómalos,
   un salto de nota exige 3 fotogramas consistentes (6 si es de octava), histéresis del nombre de nota (±10 cents extra) y del estado «afinado» (entra ≤5, sale >7 cents).
4. **Una sola fuente de verdad:** frecuencia (Hz), nota, cents, texto de estado y aguja salen del mismo valor suavizado.
5. **Aguja:** capa `CAShapeLayer` girada por GPU, animación exponencial con el `dt` real de `CADisplayLink` (independiente del FPS; se pausa en reposo). Barrido ±60° = ±50 cents; zona verde ±5 cents a escala; símbolos ♭/♯.
6. **Calibración:** A4 = 440/432 Hz; conversiones Hz↔MIDI↔cents comprobadas en tests (ida y vuelta exacta a 1e-9).
7. **Instrumentos:** guitarra (Estándar, Drop D, medio tono abajo, DADGAD) y bajo (4 cuerdas, 5 cuerdas BEADG, Drop D); selector de cuerda, cuerda más cercana resaltada, Hz, cents, tono de referencia (con armónicos reforzados en graves, sin clic, y análisis suspendido mientras suena). Se recuerdan instrumento, afinación, A4 y tono.
8. Recuperación automática del micrófono ante cambios de ruta/interrupciones.

## 4. Lector
- Botones flotantes eliminados. **Zonas laterales invisibles del 28 % del ancho** a cada lado: toque derecho = avanzar, izquierdo = retroceder. Respetan primera/última página; un toque durante la animación salta sin animar (no se pierden toques).
- No hay conflicto con zoom: pellizcar bloquea el paso de página; con la página ampliada los toques laterales se ignoran y el paginado se desactiva (el desplazamiento de la partitura ampliada es libre); con zoom 1 el deslizamiento horizontal sigue siendo el convencional.
- Doble toque: amplía en la zona central, o restablece desde cualquier zona si ya está ampliada.
- Indicador de páginas: cápsula plana, translúcida, sin blur; aparece al cambiar de página y se desvanece.
- Rendimiento: render directo con CGPDF al tamaño de pantalla (sin doble bitmap), caché de 2 PDFs abiertos, prefetch de páginas vecinas, detalle nítido por *tiles* al ampliar (solo la región visible, ≤7 MP), zoom hasta 5×, recentrado y recarga al rotar. Caché limitada a 64 MB y vaciada ante avisos de memoria.
- El orden de lectura sigue siempre el orden visual de la nota.

## 5. Editor
- Mantener pulsado (0.35 s) una imagen o PDF: háptico, la tarjeta se atenúa y una instantánea ligera sigue al dedo; **línea dorada de inserción** entre bloques o dentro de un bloque de texto (en el límite de párrafo más cercano); autodesplazamiento en los bordes.
- Se puede mover imágenes y PDF, respecto a texto y entre sí. Un arrastre nunca abre el lector (la pulsación larga cancela el toque).
- Persistencia: `NoteLogic.moveSheet` conserva ids y contenido; el contenedor verifica que no se pierda ningún adjunto antes de guardar, reordena `attachments` según los bloques y guarda de inmediato en SQLite. Formato y copias de seguridad sin cambios.

## 6. Metrónomo
Estado protegido por la cola del planificador, compensación de latencia de salida en el indicador visual, Tap Tempo con reloj monotónico, continuidad al cambiar subdivisión, recuperación tras cambios de ruta. Funciones previas conservadas.

## 7. Visual
Se añadieron *tokens* de diseño y `AtrilButton` (retroalimentación táctil barata por escala/alpha) aplicado a **todos** los botones de la app (44), y se rediseñaron el afinador y el lector. **El rediseño visual completo de las demás pantallas (lista de notas, editor, metrónomo, copias, estados vacíos) NO se ha hecho a fondo**; conservan su estética actual (ya oscura y coherente), solo con el nuevo feedback táctil.

## 8. Pruebas
**Ejecutadas aquí (fuera de Xcode):**
- Simulación Python (numpy) del MPM con 450 señales sintéticas de guitarra/bajo (44.1 y 48 kHz; fundamental débil, ruido, zumbido de red, transitorios de púa, B0): **0 errores de octava, 0 no detecciones**; falsas detecciones con ruido blanco/rosa/ronroneo: 0/1500.
- Simulación del filtro de seguimiento: jitter ≈0.3 cents, ~70–140 ms de respuesta a un salto de 20 cents; independencia de la tasa de fotogramas.
- Comprobación estática: llaves/paréntesis balanceados en todos los `.swift`; todos los archivos del disco están registrados en `project.pbxproj` y no falta ninguno.

**Escritas pero NO ejecutadas** (en `ATRILTests/AtrilCoreTests.swift`): conversiones Hz/MIDI/cents, afinaciones, detector (rango, octavas, silencio/ruido), seguimiento, reordenamiento (entre bloques, dentro de texto, no-op, ids), orden del lector, **persistencia del orden tras reabrir SQLite**, límites de índices del lector, tap tempo, ZIP.

## 9. Limitaciones y pendientes
- **No compilado ni probado en dispositivo.** Gestos del lector, arrastre del editor y afinador con micrófono real requieren prueba en el iPad Air 2.
- El detector se validó con señal sintética; la sensibilidad (puerta 0.004 RMS, claridad 0.78) puede necesitar ajuste con el micrófono real.
- Cuerdas con inarmonicidad pueden sesgar la lectura ~1–2 cents hacia arriba (la autocorrelación pondera armónicos); un afinador estroboscópico mide la fundamental.
- Imágenes: el detalle al ampliar es el de la imagen guardada (con «optimizar» activado, 1800 px); solo los PDF usan *tiles* vectoriales.
- Con la partitura ampliada, los toques laterales no pasan de página (decisión de diseño para evitar saltos accidentales).
- Arrastre: no hay accesibilidad (VoiceOver) para reordenar; las instantáneas de PDF muy largos usan solo los primeros 300 pt.
- Rediseño visual parcial (sección 7).
