[简体中文](../../../README.md) · [繁體中文](../zh-Hant/README.md) · [日本語](../ja/README.md) · [한국어](../ko/README.md) · [English](../en/README.md) · [Español](README.md) · [Русский](../ru/README.md) · [العربية](../ar/README.md)

<p align="center"><img src="../../images/eroko/cover.svg" alt="Eroko · iPhone · iPad · Mac" width="100%"></p>

<p align="center"><strong>Eroko es una app de código abierto que reúne contenido para adultos de varios sitios en iPhone, iPad y Mac.</strong></p>

Busca cómics, vídeos, novelas y obras de audio para adultos en varios sitios a la vez. Organiza tus favoritos y consulta las novedades en un solo lugar. Para proteger tu privacidad, puedes activar «Difuminar portadas» y «Bloqueo de la app».

> **18+** El contenido lo proporcionan y alojan sitios de terceros. Para usar Eroko debes tener al menos 18 años, haber alcanzado la mayoría de edad en tu lugar de residencia y respetar la legislación local.

[Descargar IPA](https://github.com/RickyUKI/Eroko/releases/latest) · [Plataformas e instalación](PLATFORMS.md) · [Catálogo de sitios](SITES.md) · [Informar de un problema](https://github.com/RickyUKI/Eroko/issues)

## Descarga y plataformas

**iPhone / iPad** · iOS 17+ · iPadOS 17+

Firma el IPA antes de instalarlo. Antes de actualizar, haz una copia de la biblioteca y conserva la identidad de firma y el identificador de la app para mantener el acceso a los datos.

**Mac** · macOS 14+ · [Xcode](../../BUILD_APPLE.md)

Compila Eroko desde el código fuente en Xcode. Elige el esquema Eroko y un Mac como destino.

Si activas la comprobación automática, la gestión de sitios buscará actualizaciones de plugins al abrirse. Revisa el origen y la versión antes de confirmar. Los plugins compatibles se actualizan por separado.

## Primeros pasos

1. En Explorar, elige una categoría y un sitio, o busca por obra, etiqueta, enlace o código.
2. Abre una obra para leerla o verla. Guárdala en Favoritos o descárgala para usarla sin conexión.

## Controles de vídeo y iPhone Duo

- **Gestos** · Toca dos veces a la izquierda o a la derecha para retroceder o avanzar 10 segundos. Toca dos veces en el centro para pausar o reanudar. Desliza el dedo en horizontal y suéltalo al llegar al tiempo deseado. Si una publicación tiene varios adjuntos, el gesto cambia de archivo. Para avanzar o retroceder, usa la barra de progreso o abre el vídeo a pantalla completa.
- **Pantalla completa** · En el iPhone, incluida la pantalla exterior del iPhone Duo, al activar la pantalla completa en vertical, la app intenta girar a horizontal. La pantalla interior sigue la orientación del sistema.
- **Con el dispositivo a medio abrir** · Si el pliegue es horizontal y hay espacio, el vídeo aparece arriba y los controles debajo. Si es vertical, el vídeo ocupa toda la pantalla y los controles evitan el pliegue.
- **Cómics** · En el modo de lectura por páginas, activa «Mostrar dos páginas al desplegar». Si hay espacio, verás una página doble. Al cambiar de vista se conserva la página actual.

## Limitaciones y preguntas

La taberna envía los mensajes, el historial, la definición del personaje, tu perfil de rol y las entradas pertinentes del libro de mundo al servicio de IA que elijas. Puede haber cargos. Las conversaciones de incógnito no se guardan automáticamente, pero generar una respuesta sigue enviando este contexto. Consulta [la taberna y los libros de mundo](SITES.md).

Las sugerencias en línea están desactivadas de forma predeterminada. Al activarlas, los sitios pueden recibir el texto antes de que envíes la búsqueda. El modo incógnito desactiva estas sugerencias y pausa las comprobaciones automáticas de suscripciones, biblioteca y actualizaciones.

La lectura, reproducción, comentarios, suscripciones y descargas dependen de cada sitio. Consulta las opciones disponibles en la app. Las actualizaciones de sitios pueden exigir actualizar la app.

La búsqueda por imagen envía imágenes al servicio elegido. El historial local no está cifrado. Las contraseñas y cookies son visibles al iniciar sesión manualmente. Ten cuidado al compartir pantalla.

**¿Cómo guardo favoritos y progreso?**

Exporta o restaura .parkbak en Más → Ajustes de la app → Almacenamiento → Copia y restauración. La restauración combina los datos y excluye las descargas. Puedes incluir opcionalmente el estado de acceso y confirmación de los sitios, incluidas las cookies, para usarlo en otro dispositivo. Las sesiones caducadas o vinculadas al dispositivo pueden requerir una nueva verificación. Las copias con cuentas de sitios o cookies requieren cifrado.

Las copias manuales se cifran con contraseña de forma predeterminada. Solo puedes desactivar el cifrado si no incluyen credenciales. Aun así, pueden contener personajes y conversaciones. Las copias automáticas se cifran con la clave local. La actualización no cifra los archivos antiguos, así que protégelos.

Las copias de la biblioteca de las aplicaciones nativas excluyen las claves del modelo.

Las partidas en línea no se incluyen en .parkbak. La importación y exportación del juego solo abarca localStorage. Excluye IndexedDB y genera archivos sin cifrar.

[Guía de registros](DIAGNOSTICS.md)

[API de plugins](SOURCE_API.md)

[Proyecto original](../../../README.upstream.md) · [AGPL-3.0-only](../../../LICENSE) · [NOTICE](../../../NOTICE.md) · [Licenses](../../licenses/README.md)
