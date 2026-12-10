# README 프로그램 사진 구성

README의 세 이미지는 최신 Chop의 실제 창을 오리지널 배경 위에 구성한 것입니다.
실제 macOS 바탕화면 전체를 캡처했다고 표현하지 않습니다.

| 입력 / 출력 | 역할 |
| --- | --- |
| `captures/grid-dark.jpg` | 실제 다크 격자 창, 2200×1504px |
| `captures/grid-light.jpg` | 실제 라이트 격자 창, 2200×1504px |
| `captures/tabs-light.jpg` | 실제 라이트 탭 창, 2200×1504px |
| `wallpaper.png` | 생성한 오리지널 배경, 1672×941px |
| `index.html` | 동일한 창 배치·모서리·그림자를 적용하는 HTML/CSS |
| `../images/chop-macos-{dark,light,tabs}.jpg` | README용 최종 JPEG, 각1280×720px |

## 촬영

2026-12-11에 main `8e56f47`의 release 앱을 CUA로 직접 촬영했습니다.
사용 중인 Chop과 분리한 임시 앱·세션·환경설정으로 실행했습니다. 공개 소스의
Sources/Tests/Resources/scripts와 Package.swift/README.md/CONTRIBUTING.md를
임시 `/tmp/Chop`에 복사해 개인 파일 대신 보여주었습니다.

- 윈도우 이름: `Chop 개발`. 상단에는 모바일 연결 버튼이 보입니다.
- Chop: 실제 `head -n 9 Package.swift` 출력. 탭에서는 `head -n 24 Package.swift` 출력.
- 로컬 서버: 실제 `python3 -m http.server 3000 -b127.0.0.1` 실행과 HTTP 200 응답.
  헤더의 `localhost:3000`은 앱이 실행 중인 프로세스에서 탐색한 주소입니다.
- 웹 미리보기: `preview.html`을 임시 `preview/index.html`로 복사해 위 서버에서 연 실제 페이지.
- 터미널 4: 중앙 `+`가 있는 빈 칸. 오른쪽 세로 영역에는 터미널·웹·GitHub 클론 추가 버튼이 보입니다.

앱 UI를 다시 그리거나 명령 출력을 합성하지 않았습니다. 촬영 후 임시 앱과 셸·서버를
종료하고 해당 촬영용 파일·환경설정만 제거했습니다.

## 배경

사용자 제공 [PCMag 참고 이미지](https://i.pcmag.com/imagery/articles/04qJdxyFGsUg83r6HTjBAdX-20..v1740591348.png)의
컬러 배경·중앙 창·여백·그림자 관계만 참고했습니다. 해당 이미지의 배경이나 앱 콘텐츠를 복사하지 않았습니다.
2026-10-15에 내장 imagegen으로 새 배경을 생성했습니다. 창이나 앱 UI는 생성 대상에서 제외했습니다.
출력은1672×941px이며 도구에 전달한 요청 해상도와 실제 출력 해상도를 구별합니다.

사용한 프롬프트:

> Create an original premium macOS-style desktop wallpaper for a software README product screenshot presentation. Asset: wallpaper background ONLY, no windows and no UI. Landscape 16:9, ideally 3840 by 2160. Broad flowing layered ribbons and sweeping curved color fields, reminiscent of refined contemporary Mac desktop wallpapers: luminous warm apricot, amber and coral near the upper center, clean saturated azure and cobalt to the right, deep ultramarine and indigo in the lower left. The colors flow in broad smooth folds with restrained fine edge highlights and realistic soft lighting, not a busy texture. Clean editorial polish and rich but controlled color. Keep the center visually calm because a large real app window will be placed there later. Fill the entire canvas edge to edge. Absolutely no text, no logo, no watermark, no desktop menu bar, no dock, no icons, no app windows, no computer hardware, no border.

## 다시 구성하기

저장소 루트에서 정적 서버를 실행합니다.

```sh
python3 -m http.server 8765 --bind 127.0.0.1
```

`http://127.0.0.1:8765/docs/showcase/?view=dark`를 열고 `view=light`, `view=tabs`도 확인합니다.
배경1280×720px, 창920×628.95px, 좌우180px/상하45.52px, 모서리13px를 CSS에서 고정합니다.
창을 둘러싼 두 겹의 CSS 그림자는 `index.html`에 기록되어 있습니다.

이번 최종 이미지는 Chop의 웹 미리보기에서 이 HTML을 렌더링해 CUA로 촬영했습니다.
촬영용 창의 파일 트리를 숨기고 탭에서 웹을 선택한 뒤, 창을1328×920pt로 맞췄습니다.
웹 페이지 배율과 앱 배율은100%입니다. 2× 창 캡처2656×1840px에서
웹 캔버스 `(0,320,2560,1440)`만 내보내므로 바깥 앱의 도구 막대와 추가 영역은 최종 이미지에 포함되지 않습니다.
원본을 `chop-composition-{light,dark,tabs}.jpg`로 같은 임시 폴더에 저장한 뒤 실행합니다.

```sh
swift docs/showcase/export.swift /tmp
```

`export.swift`는 저장된 캡처의 크기를 검사하고 지정한 영역을1280×720px JPEG로 내보냅니다.
앱이나 브라우저를 자동 조작하지 않습니다.
