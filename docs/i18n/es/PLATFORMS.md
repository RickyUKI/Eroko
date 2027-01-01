# Eroko · Plataformas e instalación

[Eroko](README.md) · [Descargar IPA](https://github.com/RickyUKI/Eroko/releases/latest)

## iPhone / iPad

Eroko 0.12.4 · iOS 18+ · iPadOS 18+

Para iOS 17 o iPadOS 17, descarga el [IPA de la versión 0.12.3](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3).

Firma el IPA antes de instalarlo. Antes de actualizar, haz una copia de la biblioteca y conserva la identidad de firma y el identificador de la app para mantener el acceso a los datos.

El sistema puede pausar las descargas y grabaciones en segundo plano. Los formatos admitidos dependen del sistema y del sitio. HLS sin conexión conserva la lista de reproducción y los segmentos en el dispositivo.

## Mac

Eroko 0.12.3 · macOS 14+

Eroko 0.12.4 ya no incluye un destino de compilación independiente para Mac. Para Mac, cambia a la etiqueta [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) y sigue la [guía de compilación de esa versión](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建). Selecciona Mac como destino en Xcode.

## Actualizaciones de la aplicación

Ve a **Más → Ajustes de la app → Acerca de → Buscar actualizaciones de la aplicación** para consultar la última versión estable en la fuente oficial de Eroko. Si hay una actualización, puedes leer las notas de la versión o abrir la página oficial de la versión. Antes de actualizar, haz una copia de seguridad de tu biblioteca.

- En el iPhone o el iPad, toca **Descargar IPA** para descargar el archivo en Eroko. Una vez verificado, puedes guardarlo o compartirlo. Firma el IPA antes de instalarlo.
- **Actualizar con LiveContainer** solo aparece cuando Eroko detecta que se está ejecutando en LiveContainer. Cuando confirmes, Eroko copiará el enlace oficial del IPA e intentará abrir LiveContainer. En LiveContainer, toca **+**, elige instalar desde una URL, pega el enlace y confirma que quieres reemplazar la copia actual de Eroko.

La opción **Buscar actualizaciones de la aplicación al iniciar** está desactivada de forma predeterminada. Aunque la actives, Eroko omite las comprobaciones automáticas en modo incógnito.

## Catálogo de sitios

Si activas la comprobación automática, la gestión de sitios buscará actualizaciones de plugins al abrirse. Revisa el origen y la versión antes de confirmar. Los plugins compatibles se actualizan por separado.

[Catálogo de sitios](SITES.md) · [API de plugins](SOURCE_API.md)
