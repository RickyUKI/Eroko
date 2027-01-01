<p align="center">
  <img src="../../images/eroko/cover.svg" width="100%" alt="Eroko · iPhone, iPad">
</p>

<p align="center" dir="ltr">
  <a href="../../../README.md">简体中文</a>&nbsp;·&nbsp;<a href="../zh-Hant/README.md">繁體中文</a>&nbsp;·&nbsp;<a href="../ja/README.md">日本語</a>&nbsp;·&nbsp;<strong>한국어</strong> &emsp;
  <a href="../en/README.md">English</a>&nbsp;·&nbsp;<a href="../es/README.md">Español</a>&nbsp;·&nbsp;<a href="../ru/README.md">Русский</a>&nbsp;·&nbsp;<a href="../ar/README.md">العربية</a>
</p>

<h1 align="center">성인 콘텐츠 통합 검색과 관리 · 18+</h1>

Eroko는 iPhone 및 iPad용 오픈 소스 앱입니다. 여러 사이트의 성인 동영상, 이미지 모음, 만화, 소설, 오디오 작품을 한 번에 검색하고 즐겨찾기와 구독, 읽기 진행 상황을 하나의 라이브러리에서 관리할 수 있습니다.

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>IPA&nbsp;다운로드</strong></a> ·
  <a href="PLATFORMS.md">설치&nbsp;안내</a> ·
  <a href="SITES.md">사이트&nbsp;목록</a> ·
  <a href="https://github.com/RickyUKI/Eroko/issues">문제&nbsp;신고</a>
</p>

> 만 18세 이상이면서 거주 지역의 법정 성년 연령에 도달한 분만 이용할 수 있습니다. 콘텐츠는 외부 사이트에서 보관하고 제공합니다. 현지 법률과 각 사이트의 이용 규칙을 준수해 주세요.

<p align="center" dir="ltr">
  <a href="../../images/eroko/library.png"><img src="../../images/eroko/library.png" width="30%" alt="즐겨찾기"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/player.png"><img src="../../images/eroko/player.png" width="30%" alt="오디오 재생"></a>&nbsp;&nbsp;
  <a href="../../images/eroko/downloads.png"><img src="../../images/eroko/downloads.png" width="30%" alt="오프라인 다운로드"></a>
</p>
<p align="center"><sub>즐겨찾기　·　오디오 재생　·　오프라인 다운로드<br>기기에 저장된 예시 콘텐츠로 시뮬레이터에서 촬영한 화면입니다.</sub></p>

## 시작하기

**iPhone / iPad** · iOS 18+ / iPadOS 18+<br>
[최신 릴리스](https://github.com/RickyUKI/Eroko/releases/latest)의 **Assets**에서 서명되지 않은 IPA를 다운로드해 직접 서명한 후 설치하세요.

[Eroko 공식 소스](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) 링크를 복사해 Polaris, AltStore Classic 또는 SideStore에 추가하면 업데이트를 확인하고 설치할 수 있습니다.

**iOS 17 · iPadOS 17 · macOS 14+**<br>
iOS 17 또는 iPadOS 17에서는 [0.12.3 IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3)를 다운로드하세요. Mac에서는 [v0.12.3 소스 코드](https://github.com/RickyUKI/Eroko/tree/v0.12.3)로 전환한 뒤 [해당 버전의 빌드 안내](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建)에 따라 Xcode에서 실행 대상을 Mac으로 지정하고 빌드하세요.

> 업데이트 전에 라이브러리를 백업하세요. 기존 앱에 덮어쓸 때는 이전과 같은 서명 ID와 앱 식별자를 사용하세요. 라이브러리 백업에는 다운로드한 미디어 파일이 포함되지 않습니다.

## Eroko 사용법

- **사이트 선택** · ‘사이트 관리’에서 자주 쓰는 사이트를 켜고 순서를 바꾸세요. 호환되는 플러그인은 ‘업데이트 확인’에서 개별적으로 업데이트할 수 있습니다.
- **통합 검색** · ‘탐색’에서 작품명, 태그 또는 번호로 검색하세요. ‘순위’에서도 작품 상세 정보와 미리보기를 확인할 수 있습니다.
- **즐겨찾기와 새 소식** · 여러 사이트의 작품을 같은 즐겨찾기 그룹에 모으고 ‘라이브러리 업데이트’에서 새 챕터를 확인하세요. 다운로드한 작품은 오프라인에서도 열 수 있습니다.
- **개인정보 보호** · ‘더 보기’에서 시크릿 모드를 켜거나 끌 수 있습니다. ‘개인정보 및 보안’에서 표지를 흐리게 표시하고 ‘화면 개인정보 보호’로 콘텐츠만 숨기거나 앱도 함께 잠글 수 있습니다.

## 자주 묻는 질문

<details>
<summary><strong>사이트를 업데이트할 때 앱을 다시 설치해야 하나요?</strong></summary>

호환되는 플러그인은 개별적으로 업데이트할 수 있습니다. 설치 전에 출처와 버전을 확인하세요. 사이트, 이미지 검색, 작품 정보 플러그인은 [별도의 브랜치](../../EROKO.md#独立站点更新)에서 배포됩니다. 직접 추가한 사이트는 기존 업데이트 주소를 사용합니다. 0.10.6 이하 버전이라면 앱부터 업데이트하세요.

</details>

<details>
<summary><strong>사이트에서 인증이나 로그인을 요청하면 어떻게 하나요?</strong></summary>

안내 문구 옆의 ‘확인하기’를 누르고 사이트의 안내에 따라 인증하세요. 페이지가 정상적으로 표시되는데도 앱으로 돌아오지 않으면 ‘원래 콘텐츠 다시 읽기’를 누르세요. 로그인이 필요하면 지원 사이트에서 ‘웹에서 로그인’을 선택하세요. 재생, 구독, 다운로드 등 지원 기능은 사이트마다 다릅니다.

</details>

<details>
<summary><strong>라이브러리를 백업하고 복원하려면 어떻게 하나요?</strong></summary>

‘더 보기 → 앱 설정 → 저장공간 → 백업 및 복원’에서 `.parkbak` 파일을 내보내거나 복원하세요. 복원하면 기존 데이터와 병합됩니다. 사이트 계정이나 쿠키를 포함할 때는 반드시 암호화해야 합니다. 수동 백업은 기본적으로 비밀번호로, 자동 백업은 기기 키로 암호화합니다.

다운로드한 파일, AI 모델 API 키, 온라인 게임 저장 데이터는 백업에 포함되지 않습니다. 게임 내 별도 가져오기와 내보내기는 `localStorage`만 지원하며 `IndexedDB`는 제외됩니다. 내보낸 게임 데이터는 암호화되지 않습니다.

기기를 옮기면 만료되었거나 기존 기기에 연결된 세션은 재인증이 필요할 수 있습니다. 암호화하지 않은 백업에도 캐릭터와 대화 기록이 포함될 수 있습니다. 앱을 업데이트해도 기존 파일은 암호화되지 않으므로 안전하게 보관하세요.

</details>

<details>
<summary><strong>어떤 데이터가 외부로 전송되나요?</strong></summary>

이미지 역검색을 사용하면 선택한 서비스로 이미지가 전송됩니다. 기기의 이미지 검색 기록은 암호화되지 않습니다. 수동 로그인 시 비밀번호와 쿠키가 화면에 표시되므로 화면 공유에 주의하세요.

‘온라인 검색 추천’은 기본적으로 꺼져 있습니다. 켜면 검색을 실행하기 전에 입력 내용이 사이트로 전송될 수 있습니다. 시크릿 모드에서는 온라인 검색 추천이 꺼지고 구독, 라이브러리, 업데이트 자동 확인이 일시 중지됩니다.

‘선술집’은 답변을 생성할 때 메시지, 대화 기록, 캐릭터 설정, 페르소나와 조건에 맞는 세계관 설정집 항목을 선택한 AI 서비스로 전송합니다. 요금이 발생할 수 있습니다. 시크릿 모드에서도 이 정보는 전송되며 대화는 자동 저장되지 않습니다.

</details>

## 문서와 소스 코드

[변경 내역](https://github.com/RickyUKI/Eroko/releases) · [빌드와 테스트](../../BUILD_APPLE.md) · [플러그인 API](SOURCE_API.md) · [로그 안내](DIAGNOSTICS.md) · [소스 코드 다운로드](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

[RickyUKI](https://github.com/RickyUKI)가 [twobirdsfly의 원본 프로젝트](../../../README.upstream.md)를 바탕으로 Eroko를 재구성하고 독립적으로 유지 관리하고 있습니다. 원작자와 기여자 여러분께 감사드립니다.

[AGPL-3.0-only](../../../LICENSE) · [변경 사항 고지](../../../NOTICE.md) · [타사 라이선스](../../licenses/README.md) · [소재 출처](../../media/CREDITS.md)
