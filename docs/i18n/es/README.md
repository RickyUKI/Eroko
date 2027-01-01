<p align="center">
  <img src="../../images/eroko/cover.svg" width="100%" alt="Eroko · iPhone, iPad">
</p>

<p align="center" dir="ltr">
  <a href="../../../README.md">简体中文</a>&nbsp;·&nbsp;<a href="../zh-Hant/README.md">繁體中文</a>&nbsp;·&nbsp;<a href="../ja/README.md">日本語</a>&nbsp;·&nbsp;<a href="../ko/README.md">한국어</a> &emsp;
  <a href="../en/README.md">English</a>&nbsp;·&nbsp;<strong>Español</strong>&nbsp;·&nbsp;<a href="../ru/README.md">Русский</a>&nbsp;·&nbsp;<a href="../ar/README.md">العربية</a>
</p>

<h1 align="center">Agregador de contenido para adultos · 18+</h1>

Eroko es una app de código abierto para iPhone y iPad. Busca vídeos, galerías, cómics, novelas y obras de audio para adultos en varios sitios a la vez. Gestiona tus favoritos, suscripciones y progreso de lectura en una sola biblioteca.

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>Descargar&nbsp;IPA</strong></a> ·
  <a href="PLATFORMS.md">Guía&nbsp;de&nbsp;instalación</a> ·
  <a href="SITES.md">Catálogo&nbsp;de&nbsp;sitios</a> ·
  <a href="https://github.com/RickyUKI/Eroko/issues">Informar&nbsp;de&nbsp;un&nbsp;problema</a>
</p>

> Debes tener al menos 18 años y haber alcanzado la mayoría de edad en tu lugar de residencia. Los sitios de terceros proporcionan y alojan el contenido. Respeta la legislación local y las normas de cada sitio.

<p align="center" dir="ltr">
  <a href="../../images/eroko/library.png"><img src="../../images/eroko/library.png" width="30%" alt="Biblioteca de favoritos"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/player.png"><img src="../../images/eroko/player.png" width="30%" alt="Reproducción de audio"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/downloads.png"><img src="../../images/eroko/downloads.png" width="30%" alt="Descargas para uso sin conexión"></a>
</p>
<p align="center"><sub>Biblioteca de favoritos　·　Reproducción de audio　·　Descargas para uso sin conexión<br>Capturas del simulador con contenido de ejemplo guardado en el dispositivo</sub></p>

## Primeros pasos

**iPhone / iPad** · iOS 18+ / iPadOS 18+<br>
Descarga el IPA sin firmar desde la sección **Assets** de la [última versión](https://github.com/RickyUKI/Eroko/releases/latest). Fírmalo antes de instalarlo.

Para consultar e instalar las actualizaciones, copia el enlace de la [fuente oficial de Eroko](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) y añádelo a Polaris, AltStore Classic o SideStore.

**iOS 17 · iPadOS 17 · macOS 14+**<br>
Para iOS 17 o iPadOS 17, descarga el [IPA de la versión 0.12.3](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3). Para Mac, cambia a la etiqueta [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) y sigue la [guía de compilación de esa versión](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建). Selecciona Mac como destino en Xcode.

> Haz una copia de la biblioteca antes de actualizar. Usa la misma identidad de firma y el mismo identificador de la app al instalar la nueva versión. La copia de la biblioteca excluye los archivos descargados.

## Cómo usar Eroko

- **Elige tus sitios** · Activa y ordena los sitios que usas en «Gestionar sitios». En «Buscar actualizaciones» puedes actualizar los plugins compatibles por separado.
- **Busca en varios sitios** · En «Explorar», busca por título, etiqueta o código. También puedes abrir una obra desde «Rankings» para ver su ficha y una vista previa.
- **Organiza tus favoritos** · Agrupa obras de distintos sitios en «Favoritos» y consulta los capítulos nuevos en «Actualizaciones de la biblioteca». Descarga las obras que lo permitan para abrirlas sin conexión.
- **Configura tu privacidad** · Activa el «Modo incógnito» en «Más». En «Privacidad y seguridad» puedes difuminar las portadas y usar «Privacidad de pantalla» para ocultar el contenido con o sin bloqueo de la app.

## Preguntas frecuentes

<details>
<summary><strong>¿Tengo que reinstalar Eroko para actualizar los sitios?</strong></summary>

Los plugins compatibles se actualizan por separado. Comprueba el origen y la versión antes de confirmar la instalación. Los plugins de sitios, búsqueda por imagen y metadatos se publican en [ramas independientes](../../EROKO.md#独立站点更新). Los sitios añadidos a mano conservan su dirección de actualización original. Si usas la versión 0.10.6 o una anterior, actualiza primero la aplicación.

</details>

<details>
<summary><strong>¿Qué hago si un sitio me pide verificar el acceso o iniciar sesión?</strong></summary>

Pulsa «Confirmar acceso» junto al aviso y sigue las instrucciones del sitio. Si ya ves la página y la app no vuelve automáticamente, pulsa «Volver a leer el contenido original». Para identificarte, elige «Iniciar sesión en la web» si el sitio lo permite. Las funciones disponibles varían según el sitio.

</details>

<details>
<summary><strong>¿Cómo hago una copia de la biblioteca y la restauro?</strong></summary>

En «Más → Ajustes de la app → Almacenamiento → Copia y restauración» puedes exportar o restaurar un archivo `.parkbak`. La restauración combina los favoritos y el progreso de lectura. La copia excluye las descargas, las claves de API de los modelos de IA y las partidas de juegos en línea. Desde el juego solo puedes importar y exportar datos de `localStorage`. Los archivos exportados no incluyen `IndexedDB` y se guardan sin cifrar.

Las copias manuales se cifran con contraseña de forma predeterminada. El cifrado es obligatorio si incluyes cuentas de sitios o cookies. Las copias automáticas se cifran con una clave local. Protege también las copias antiguas y las que guardes sin cifrar. Pueden contener personajes y conversaciones. La actualización no cifra los archivos anteriores.

Tras cambiar de dispositivo, es posible que tengas que volver a verificar las sesiones caducadas o vinculadas al dispositivo anterior.

</details>

<details>
<summary><strong>¿Qué datos se envían a terceros?</strong></summary>

La búsqueda por imagen envía la imagen al servicio que elijas. El historial local no está cifrado. Al iniciar sesión manualmente pueden verse contraseñas y cookies. Tenlo en cuenta al compartir pantalla.

Las sugerencias en línea están desactivadas de forma predeterminada. Si las activas, los sitios pueden recibir texto mientras escribes. El modo incógnito desactiva las sugerencias y pausa las comprobaciones automáticas de suscripciones, biblioteca y actualizaciones.

La «Taberna» envía los mensajes, el historial de la conversación, la descripción del personaje, tu perfil de rol y las entradas pertinentes del libro de mundo al servicio de IA que elijas. El servicio puede cobrar por las respuestas. En modo incógnito se sigue enviando este contexto, aunque las conversaciones no se guardan automáticamente.

</details>

## Documentación y código fuente

[Historial de versiones](https://github.com/RickyUKI/Eroko/releases) · [Compilación y pruebas](../../BUILD_APPLE.md) · [API de plugins](SOURCE_API.md) · [Guía de registros](DIAGNOSTICS.md) · [Descargar código fuente](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

[RickyUKI](https://github.com/RickyUKI) mantiene Eroko de forma independiente y lo ha rediseñado a partir del [proyecto original de twobirdsfly](../../../README.upstream.md). Gracias a su autor y a todas las personas que han contribuido al proyecto.

[AGPL-3.0-only](../../../LICENSE) · [Declaración de modificaciones](../../../NOTICE.md) · [Licencias de terceros](../../licenses/README.md) · [Créditos de los recursos](../../media/CREDITS.md)
