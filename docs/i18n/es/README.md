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
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.ipa"><strong>Descargar&nbsp;IPA&nbsp;0.12.4</strong></a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.sha256">SHA-256</a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/tag/v0.12.4">Novedades</a><br>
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

En Eroko, abre **Más → Ajustes de la app → Acerca de → Buscar actualizaciones de la aplicación**. Pulsa **Descargar IPA** para guardar o compartir el archivo una vez verificado.

Para consultar e instalar las actualizaciones, copia el enlace de la [fuente oficial de Eroko](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) y añádelo a Polaris, AltStore Classic o SideStore.

> Haz una copia de la biblioteca antes de actualizar. Usa la misma identidad de firma y el mismo identificador de la app al instalar la nueva versión. La copia de la biblioteca excluye los archivos descargados.

<details>
<summary><strong>iOS 17 · iPadOS 17 · macOS 14+</strong></summary>

Para iOS 17 o iPadOS 17, descarga el [IPA de la versión 0.12.3](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3). Para Mac, cambia a la etiqueta [v0.12.3](https://github.com/RickyUKI/Eroko/tree/v0.12.3) y sigue la [guía de compilación de esa versión](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建). Selecciona Mac como destino en Xcode.

</details>

## Cómo usar Eroko

- **Elige tus sitios** · Activa y ordena los sitios que usas en «Gestionar sitios». En «Buscar actualizaciones» puedes actualizar los plugins compatibles por separado.
- **Busca en varios sitios** · En «Explorar», busca por título, etiqueta o código. También puedes abrir una obra desde «Rankings» para ver su ficha y una vista previa.
- **Organiza tus favoritos** · Agrupa obras de distintos sitios en «Favoritos» y consulta los capítulos nuevos en «Actualizaciones de la biblioteca». Descarga las obras que lo permitan para abrirlas sin conexión.
- **Suscripciones** · En Explorar → Suscripciones puedes seguir canales, creadores o palabras clave según lo que admita cada sitio.
- **Apariencia** · En Más → Ajustes de la app → Apariencia puedes cambiar entre los modos claro y oscuro, probar colores de acento o volver a «Predeterminado del sistema».
- **Configura tu privacidad** · Activa el «Modo incógnito» en «Más». En «Privacidad y seguridad» puedes difuminar las portadas y usar «Privacidad de pantalla» para ocultar el contenido con o sin bloqueo de la app. Puedes seguir haciendo capturas de pantalla.

## Preguntas frecuentes

<details>
<summary><strong>¿Tengo que reinstalar Eroko para actualizar los sitios?</strong></summary>

Los plugins compatibles se actualizan por separado. Comprueba el origen y la versión antes de confirmar la instalación. Los plugins de sitios, búsqueda por imagen y metadatos se publican en [ramas independientes](../../EROKO.md#独立站点更新). Los sitios añadidos a mano conservan su dirección de actualización original. Si usas la versión 0.10.6 o una anterior, actualiza primero la aplicación.

La versión 0.12.4 incluye 86 plugins de sitios, 8 de búsqueda inversa de imágenes y 9 de metadatos y clasificaciones.

</details>

<details>
<summary><strong>¿Qué hago si un sitio me pide verificar el acceso o iniciar sesión?</strong></summary>

**Verificación** · Pulsa **Confirmar acceso** y sigue las instrucciones del sitio. Eroko volverá automáticamente al terminar. Si la página no avanza, pulsa el botón de recarga de la esquina superior derecha. Si ya ves el sitio y aparece **Volver a leer el contenido original**, pulsa esa opción para intentarlo de nuevo.

**Inicio de sesión** · Elige un sitio en **Más → Gestionar cuentas de sitios**. Si ofrece **Iniciar sesión en la web**, inicia sesión y pulsa **Listo**. En los demás casos, sigue las indicaciones del sitio.

</details>

<details>
<summary><strong>¿Por qué no aparecen mis canales de Telegram al iniciar sesión?</strong></summary>

Los canales no se importan automáticamente. Abre **Explorar → Suscripciones → Canales unidos o seguidos → Telegram** y pulsa **Abrir Telegram**. Entra en un canal o grupo al que pertenezcas y pulsa **Añadir suscripción**. Si lo confirmas, Eroko usará la sesión de Telegram de este dispositivo para mostrar temporalmente los mensajes recientes de canales privados y grupos. Telegram podría marcarlos como leídos.

</details>

<details>
<summary><strong>¿Cómo hago una copia de la biblioteca y la restauro?</strong></summary>

Ve a «Más → Ajustes de la app → Almacenamiento → Copia y restauración» y pulsa «Crear copia de seguridad». Para cambiar de dispositivo, pulsa «Compartir» en «Copia de seguridad local», transfiere el archivo `.parkbak` y elige «Restaurar desde archivo» en el nuevo dispositivo.

Las copias manuales se cifran con contraseña por defecto. El cifrado es obligatorio si incluyen cuentas de sitios o cookies. Las copias automáticas usan una clave local y solo se restauran en el dispositivo original. La restauración combina los favoritos y el progreso y sustituye los ajustes y las sesiones de los sitios incluidos en la copia. Las sesiones caducadas o vinculadas al dispositivo anterior pueden requerir otra verificación.

Las copias excluyen descargas, claves de API de servicios de IA y partidas en línea. El juego exporta por separado `localStorage` sin cifrar y excluye `IndexedDB`. Protege las copias sin cifrar, que pueden contener personajes y conversaciones. Actualizar la app no cifra los archivos anteriores.

</details>

<details>
<summary><strong>¿Qué datos se envían a terceros?</strong></summary>

Al buscar en varios sitios, los que ofrecen sugerencias pueden recibir lo que escribes antes de enviar la búsqueda. El modo incógnito pausa la comprobación automática de novedades en suscripciones y biblioteca y de actualizaciones de la app. Aun así, se envían solicitudes a los sitios.

La búsqueda por imagen envía la imagen al servicio que elijas. El historial local de estas búsquedas no está cifrado. Al iniciar sesión manualmente pueden verse contraseñas y cookies. Tenlo en cuenta al compartir pantalla.

La «Taberna» envía los mensajes, el historial de la conversación, la descripción del personaje, tu perfil de rol y las entradas pertinentes del libro de mundo al servicio de IA que elijas. El servicio puede cobrar por las respuestas. En modo incógnito se sigue enviando este contexto, aunque las conversaciones no se guardan automáticamente.

</details>

## Documentación y código fuente

[Historial de versiones](https://github.com/RickyUKI/Eroko/releases) · [Compilación y pruebas](../../BUILD_APPLE.md) · [API de plugins](SOURCE_API.md) · [Guía de registros](DIAGNOSTICS.md) · [Descargar código fuente](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

[RickyUKI](https://github.com/RickyUKI) mantiene Eroko de forma independiente y lo ha rediseñado a partir del [proyecto original de twobirdsfly](../../../README.upstream.md). Gracias a su autor y a todas las personas que han contribuido al proyecto.

[AGPL-3.0-only](../../../LICENSE) · [Declaración de modificaciones](../../../NOTICE.md) · [Licencias de terceros](../../licenses/README.md) · [Créditos de los recursos](../../media/CREDITS.md)
