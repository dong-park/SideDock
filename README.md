<img src="icon.png" width="128" alt="SideDock 아이콘">

# SideDock

`Cmd+클릭`하면 커서 자리에 앱 팔레트가 펼쳐지는 macOS 앱입니다. Dock까지 커서를 옮기지 않고 앱을 바꾸거나 엽니다.

<img src="docs/demo.gif" width="660" alt="Cmd+클릭으로 팔레트를 열고, Cmd를 한 번 톡 눌러 모든 앱을 펼친 뒤 계산기를 실행하는 모습">

## 기능

- **앱 팔레트**: `Cmd+클릭`하면 Dock에 있는 앱이 커서 자리에 펼쳐집니다. 고르면 그 앱으로 넘어갑니다. 바깥을 클릭하면 닫힙니다.
- **모든 앱**: 팔레트의 `+`를 누르거나 `Cmd`를 한 번 톡 누르면 설치된 앱이 최근에 연 순서로 펼쳐집니다. 누르면 실행됩니다. `Cmd`를 다시 누르면 접힙니다.
- **즐겨찾기**: 아이콘을 오른쪽 클릭해 추가합니다. 추가한 앱은 모든 앱 목록의 맨 위에 나옵니다.
- **알림 점**: Slack 같은 앱의 알림을 Dock에서 읽어 표시합니다.
- **커서 따라가기**: 다른 모니터에 있는 앱으로 바꾸면 그 앱 창 한가운데로 커서를 옮깁니다. 환경설정에서 켭니다.

<img src="docs/all-apps.png" width="600" alt="설치된 앱이 모두 펼쳐진 팔레트">

## 설치

Apple Silicon Mac, macOS 26 이상, Node.js 18 이상이 필요합니다.

```bash
npx github:dong-park/SideDock
```

`~/Applications`에 설치하고 바로 실행합니다. 새 버전이 나오면 메뉴 막대의 닥스훈트 메뉴에 「업데이트」가 생깁니다. 누르면 새 버전으로 바꾸고 다시 켭니다. 새 버전은 하루에 한 번 GitHub에서 확인합니다. 처음 설치했으면 메뉴 막대의 닥스훈트 아이콘을 누르고 「손쉬운 사용 권한 켜기…」를 고르세요.

Apple의 공증을 받지 않은 앱입니다. 설치 스크립트는 [install.mjs](install.mjs)에서 볼 수 있습니다.

지우려면 SideDock을 종료하고 `~/Applications/SideDock.app`을 휴지통에 넣으세요.

### 직접 빌드하기

Xcode Command Line Tools가 필요합니다.

```bash
git clone https://github.com/dong-park/SideDock.git
cd SideDock
./build.sh
open ~/Applications/SideDock.app
```

## 설정

메뉴 막대의 닥스훈트 아이콘을 누르고 「환경설정…」을 고릅니다.

<img src="docs/settings.png" width="520" alt="SideDock 환경설정 창">

- **팔레트를 여는 클릭**: 함께 누를 키와 마우스 버튼을 고릅니다. 처음에는 `Cmd+왼쪽 클릭`입니다.
- **모든 앱 펼치기**: 한 번 톡 누를 키를 고르거나 끕니다.
- **커서도 앱을 따라가기**: 처음에는 꺼져 있습니다.
- **화면 오른쪽에 막대 보이기**: 창 위에 겹쳐 뜨는 작은 Dock을 켭니다. 처음에는 꺼져 있습니다.
- **원래 Dock 숨기기**: 진짜 Dock을 자동으로 숨깁니다. SideDock을 종료하면 처음 상태로 돌아갑니다.
- **로그인할 때 자동 실행**: 켜고 끕니다.
- **손쉬운 사용 권한**: 알림 점을 보려면 필요합니다. 권한이 없으면 팔레트를 여는 클릭이 아래 앱에도 전달됩니다.

<img src="docs/bar.png" width="220" alt="화면 오른쪽에 떠 있는 막대">

## 알아 둘 점

- 권한을 켜면 팔레트가 `Cmd+클릭`을 가져갑니다. 링크를 새 탭으로 여는 `Cmd+클릭`을 계속 쓰려면 환경설정에서 여는 클릭을 바꾸세요.
- 직접 다시 빌드하면 손쉬운 사용 권한이 풀릴 수 있습니다. 시스템 설정 목록에서 SideDock을 지우고 다시 켜세요.
- 강제 종료해서 진짜 Dock이 숨은 채로 남으면 `Option+Cmd+D`를 누르세요.
- 진짜 Dock의 자동 숨김을 바꿀 때 macOS 비공개 함수를 씁니다. macOS가 업데이트되면 동작하지 않을 수 있습니다.

## 라이선스

[MIT](LICENSE)
