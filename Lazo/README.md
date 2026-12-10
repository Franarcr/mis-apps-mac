# Lazo

Organizador de ventanas para macOS (14+), inspirado en Lasso. Es una app con ventana (solo aparece en el Dock mientras la ventana está abierta, sin icono en la barra de menú) y necesita el permiso de **Accesibilidad** para mover las ventanas de otras apps.

## Cómo se usa

**Lo rápido (como Lasso):** pon el ratón sobre una ventana y pulsa **⌥⇧L** (Opción + Mayúsculas + L). Aparece la cuadrícula de cada monitor encima de la pantalla real: haz clic o arrastra sobre las celdas y la ventana se coloca ahí (Esc cancela). Si la ventana estaba en pantalla completa, Lazo la saca de ese modo antes de colocarla.

**La ventana de Lazo** (clic en el Dock o **⌃⌥⌘Espacio**) sirve para configurar la cuadrícula de cada monitor y colocar ventanas eligiéndolas de una lista (solo las del escritorio actual, no minimizadas):

1. Abre Lazo desde el Dock (o con ⌃⌥⌘Espacio) y elige arriba la ventana que quieres colocar.
2. Verás tus pantallas, cada una con su nombre, su fondo de escritorio y **su propia cuadrícula** (columnas × filas, ajustables encima de cada una y recordadas por monitor). La ventana actual aparece marcada con una línea discontinua.
3. **Arrastra sobre la cuadrícula de la pantalla donde la quieras**: la ventana se mueve a ese monitor, ocupa esa zona y Lazo se oculta.

## Guardar y restaurar el escritorio

En la barra **Escritorio guardado** de la ventana de Lazo:

- **Guardar escritorio** apunta dónde está cada ventana abierta (app, título y posición dentro de su monitor).
- **Restaurar** (o **⌥⇧R** desde cualquier app) las vuelve a dejar igual. Las ventanas se emparejan por título y, si cambió, por orden dentro de cada app. Si falta un monitor, van a la pantalla principal con las mismas proporciones.
- **Abrir las apps que falten**: abre las apps del escritorio guardado que no estén abiertas y coloca sus ventanas en cuanto aparecen.
- **Restaurar al desbloquear** (activado de serie): al bloquear la pantalla, o cuando se apagan los monitores, Lazo apunta dónde está cada ventana; al desbloquear las devuelve a su sitio (a los 2 y a los 7 segundos, y otra vez si los monitores se reconectan en los 20 segundos siguientes). Arregla que macOS, al despertar, a veces intercambie las ventanas de los dos monitores externos. Esta foto no reemplaza el escritorio guardado.
- **Restaurar al iniciar sesión**: al encender el Mac, Lazo se abre sola en segundo plano y deja el escritorio como lo guardaste.

Los monitores externos se reconocen por marca y modelo, porque macOS a veces les cambia el identificador al despertar (si hay dos iguales, se usa el identificador).

Solo se guardan las ventanas del escritorio actual que no estén minimizadas (macOS no permite manejar las de otros escritorios).

## Distribuciones

En la barra lateral están las distribuciones guardadas (mitades, tercios, maximizar… y las tuyas):

- **Grabar**: pulsa *Grabar* y dibuja una zona en la cuadrícula; se guarda como distribución nueva. Haz clic en su nombre para cambiarlo.
- **Atajo**: pulsa el botón de la derecha y escribe la combinación (con ⌃, ⌥ o ⌘). Esc cancela y ⌫ lo quita.
- Doble clic aplica la distribución; clic derecho para quitar el atajo o eliminarla.
- Menú *Distribuciones*: importar, exportar (archivo `.json`) y restablecer las de serie.

## Acciones rápidas

| Atajo | Acción |
| --- | --- |
| ⌥⇧L | Cuadrícula sobre la pantalla para la ventana bajo el ratón (se puede cambiar en la ventana de Lazo) |
| ⌃⌥⌘Espacio | Abrir la ventana de Lazo |
| ⌃⌥← / ⌃⌥→ / ⌃⌥↑ / ⌃⌥↓ | Mitades (distribuciones de serie) |
| ⌃⌥↩ | Maximizar |
| ⌃⌥1 / 2 / 3 / 4 | Tercios y dos tercios |
| ⌃⌥C | Centrar |
| ⌃⌥⌫ | Restaurar el tamaño anterior |
| ⌃⌥⌘→ / ⌃⌥⌘← | Siguiente / anterior pantalla |
| ⌥⇧R | Restaurar el escritorio guardado |
| ⌃⌥ + arrastrar | Mover cualquier ventana desde cualquier punto (con ⇧, cambiar su tamaño) |

Lazo se abre sola al iniciar sesión (sin ventana; se puede quitar en el menú *Lazo*). Con la ventana cerrada **no aparece en el Dock**: se vuelve a abrir con ⌃⌥⌘Espacio o desde Aplicaciones. **⌘Q solo cierra la ventana**: sin preguntar nada; para salir de verdad está *Lazo → Salir de Lazo* (sin Lazo no se recolocan las ventanas al desbloquear). El registro (`~/Library/Logs/Lazo/lazo.log`) anota cuándo y por qué se cierra.

Abajo se ajustan la separación entre ventanas y si los atajos colocan la ventana activa o la que está bajo el ratón. Al cerrar la ventana, Lazo sigue funcionando en segundo plano para que los atajos respondan.

## Compilar

```bash
./build.sh                                         # compila e instala en /Applications
.build/release/Lazo --snapshot ventana.png          # imagen de la ventana con datos de ejemplo
```
